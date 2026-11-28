-- =====================================================================
-- MOTIF v2.1 :: 17 Billing, 7-Day Past-Due Grace & Entitlements (Batch 4)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 17.1 Approved Free-tier & Paid-tier Entitlement Values
-- ---------------------------------------------------------------------
INSERT INTO public.feature_entitlements (plan_id, feature_key, entitlement_value) VALUES
  -- Free tier updates
  ('free', 'max_active_projects',    5),
  ('free', 'storage_bytes',          262144000),   -- 250 MiB
  ('free', 'max_seats',              3),           -- owner + 2 additional admin/member seats
  ('free', 'max_active_clients',     5),
  ('free', 'max_published_listings', 3),
  ('free', 'max_collaborators',      3),
  -- Paid tiers: unlimited (-1) for new client, listing, and collaborator keys
  ('creator_pro',    'max_active_clients',     -1),
  ('creator_pro',    'max_published_listings', -1),
  ('creator_pro',    'max_collaborators',      -1),
  ('studio_starter', 'max_active_clients',     -1),
  ('studio_starter', 'max_published_listings', -1),
  ('studio_starter', 'max_collaborators',      -1),
  ('studio_scale',   'max_active_clients',     -1),
  ('studio_scale',   'max_published_listings', -1),
  ('studio_scale',   'max_collaborators',      -1)
ON CONFLICT (plan_id, feature_key) DO UPDATE
  SET entitlement_value = EXCLUDED.entitlement_value;

-- ---------------------------------------------------------------------
-- 17.2 Seven-day past_due grace period & webhook ordering columns
-- ---------------------------------------------------------------------
ALTER TABLE public.subscriptions
  ADD COLUMN IF NOT EXISTS past_due_since TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_stripe_event_created BIGINT NOT NULL DEFAULT 0;

ALTER TABLE public.billing_webhook_events
  ADD COLUMN IF NOT EXISTS claimed_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now());

ALTER TABLE public.billing_webhook_events
  DROP CONSTRAINT IF EXISTS billing_webhook_events_status_check;
ALTER TABLE public.billing_webhook_events
  ADD CONSTRAINT billing_webhook_events_status_check
  CHECK (status IN ('processing', 'processed', 'failed', 'ignored'));

-- Effective plan helper: past_due keeps paid plan for 7 days from past_due_since
CREATE OR REPLACE FUNCTION private.effective_subscription_plan(
  p_status         TEXT,
  p_plan_id        TEXT,
  p_past_due_since TIMESTAMPTZ
)
RETURNS TEXT LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN p_status IN ('active', 'trialing') THEN p_plan_id
    WHEN p_status = 'past_due'
     AND (p_past_due_since IS NULL OR p_past_due_since > timezone('utc', now()) - interval '7 days')
      THEN p_plan_id
    ELSE 'free'
  END;
$$;

-- Sync workspace plan_id/plan on subscription changes (preserving 7-day past_due grace)
CREATE OR REPLACE FUNCTION private.subscription_sync_plan()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_plan text;
  v_tier text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_plan := 'free';
  ELSE
    v_plan := private.effective_subscription_plan(NEW.status, NEW.plan_id, NEW.past_due_since);
  END IF;

  SELECT tier INTO v_tier FROM public.plans WHERE id = v_plan;
  IF coalesce(NEW.owner_type, OLD.owner_type) = 'workspace' THEN
    UPDATE public.workspaces
       SET plan_id = v_plan, plan = v_tier
     WHERE id = coalesce(NEW.owner_id, OLD.owner_id)
       AND (plan_id IS DISTINCT FROM v_plan OR plan IS DISTINCT FROM v_tier);
  ELSE
    UPDATE public.workspaces
       SET plan_id = v_plan, plan = v_tier
     WHERE type = 'personal'
       AND created_by = coalesce(NEW.owner_id, OLD.owner_id)
       AND (plan_id IS DISTINCT FROM v_plan OR plan IS DISTINCT FROM v_tier);
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;

DROP TRIGGER IF EXISTS subscriptions_sync_plan ON public.subscriptions;
CREATE TRIGGER subscriptions_sync_plan
  AFTER INSERT OR UPDATE OF status, plan_id, past_due_since OR DELETE ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION private.subscription_sync_plan();

-- Idempotent scheduled grace-period enforcement (downgrades effective workspace plan to free at >= 7 days)
CREATE OR REPLACE FUNCTION private.enforce_past_due_grace()
RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_rec   RECORD;
  v_count INT := 0;
BEGIN
  FOR v_rec IN
    SELECT s.id, s.owner_type, s.owner_id
      FROM public.subscriptions s
     WHERE s.status = 'past_due'
       AND s.past_due_since IS NOT NULL
       AND s.past_due_since <= timezone('utc', now()) - interval '7 days'
     FOR UPDATE SKIP LOCKED
  LOOP
    IF v_rec.owner_type = 'workspace' THEN
      UPDATE public.workspaces
         SET plan_id = 'free', plan = 'free'
       WHERE id = v_rec.owner_id AND (plan_id <> 'free' OR plan <> 'free');
    ELSE
      UPDATE public.workspaces
         SET plan_id = 'free', plan = 'free'
       WHERE type = 'personal' AND created_by = v_rec.owner_id AND (plan_id <> 'free' OR plan <> 'free');
    END IF;
    IF FOUND THEN
      v_count := v_count + 1;
    END IF;
  END LOOP;
  RETURN v_count;
END $$;

REVOKE ALL ON FUNCTION private.effective_subscription_plan(text, text, timestamptz),
  private.enforce_past_due_grace() FROM PUBLIC, anon, authenticated;

SELECT cron.schedule('motif-enforce-past-due-grace', '*/15 * * * *', $$SELECT private.enforce_past_due_grace();$$);

-- ---------------------------------------------------------------------
-- 17.3 Atomic webhook claim, completion, and out-of-order-safe apply RPCs
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_billing_webhook_event(
  p_event_id   TEXT,
  p_provider   TEXT,
  p_event_type TEXT,
  p_payload    JSONB
)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_ins     text;
  v_status  text;
  v_claimed timestamptz;
BEGIN
  INSERT INTO public.billing_webhook_events (id, provider, event_type, payload, status, claimed_at)
  VALUES (p_event_id, p_provider, p_event_type, p_payload, 'processing', timezone('utc', now()))
  ON CONFLICT (id) DO NOTHING
  RETURNING id INTO v_ins;

  IF v_ins IS NOT NULL THEN
    RETURN 'claimed';
  END IF;

  SELECT status, claimed_at
    INTO v_status, v_claimed
    FROM public.billing_webhook_events
   WHERE id = p_event_id
     FOR UPDATE;

  IF v_status IN ('processed', 'ignored') THEN
    RETURN 'duplicate';
  END IF;

  -- Allow retry on failed events or abandoned processing claims (> 5 minutes old)
  IF v_status = 'failed' OR (v_status = 'processing' AND v_claimed < timezone('utc', now()) - interval '5 minutes') THEN
    UPDATE public.billing_webhook_events
       SET status = 'processing',
           payload = p_payload,
           claimed_at = timezone('utc', now())
     WHERE id = p_event_id;
    RETURN 'claimed';
  END IF;

  RETURN 'in_progress';
END $$;

CREATE OR REPLACE FUNCTION public.complete_billing_webhook_event(
  p_event_id TEXT,
  p_status   TEXT
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  UPDATE public.billing_webhook_events
     SET status = p_status,
         processed_at = timezone('utc', now())
   WHERE id = p_event_id;
END $$;

CREATE OR REPLACE FUNCTION public.apply_stripe_subscription_state(
  p_event_id             TEXT,
  p_event_created        BIGINT,
  p_is_authoritative     BOOLEAN,
  p_owner_type           TEXT,
  p_owner_id             UUID,
  p_plan_id              TEXT,
  p_customer_id          TEXT,
  p_subscription_id      TEXT,
  p_status               TEXT,
  p_period_start         TIMESTAMPTZ,
  p_period_end           TIMESTAMPTZ,
  p_cancel_at_period_end BOOLEAN
)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_existing      public.subscriptions%ROWTYPE;
  v_past_due_at   timestamptz;
BEGIN
  SELECT * INTO v_existing
    FROM public.subscriptions
   WHERE provider_subscription_id = p_subscription_id
     FOR UPDATE;

  -- Reject stale out-of-order events (unless caller fetched authoritative current Stripe state)
  IF FOUND AND NOT coalesce(p_is_authoritative, false) THEN
    IF p_event_created < v_existing.last_stripe_event_created THEN
      UPDATE public.billing_webhook_events
         SET status = 'ignored', processed_at = timezone('utc', now())
       WHERE id = p_event_id;
      RETURN 'ignored_stale';
    END IF;
    -- Equal-second events without authoritative fetch cannot regress terminal/recovered state
    IF p_event_created = v_existing.last_stripe_event_created
       AND v_existing.status IN ('active', 'trialing', 'canceled')
       AND p_status = 'past_due' THEN
      UPDATE public.billing_webhook_events
         SET status = 'ignored', processed_at = timezone('utc', now())
       WHERE id = p_event_id;
      RETURN 'ignored_equal_ts';
    END IF;
  END IF;

  -- Compute past_due_since: preserve original timestamp on repeated past_due; clear on recovery/cancel
  IF p_status = 'past_due' THEN
    IF FOUND AND v_existing.status = 'past_due' AND v_existing.past_due_since IS NOT NULL THEN
      v_past_due_at := v_existing.past_due_since;
    ELSE
      v_past_due_at := coalesce(to_timestamp(nullif(p_event_created, 0)), timezone('utc', now()));
    END IF;
  ELSE
    v_past_due_at := NULL;
  END IF;

  INSERT INTO public.subscriptions (
    owner_type, owner_id, plan_id, provider,
    provider_customer_id, provider_subscription_id, status,
    current_period_start, current_period_end, cancel_at_period_end,
    past_due_since, last_stripe_event_created
  ) VALUES (
    p_owner_type, p_owner_id, p_plan_id, 'stripe',
    p_customer_id, p_subscription_id, p_status,
    coalesce(p_period_start, timezone('utc', now())),
    coalesce(p_period_end, timezone('utc', now()) + interval '30 days'),
    coalesce(p_cancel_at_period_end, false),
    v_past_due_at,
    greatest(coalesce(p_event_created, 0), coalesce(v_existing.last_stripe_event_created, 0))
  )
  ON CONFLICT (provider_subscription_id) DO UPDATE
    SET plan_id                   = EXCLUDED.plan_id,
        provider_customer_id      = EXCLUDED.provider_customer_id,
        status                    = EXCLUDED.status,
        current_period_start      = EXCLUDED.current_period_start,
        current_period_end        = EXCLUDED.current_period_end,
        cancel_at_period_end      = EXCLUDED.cancel_at_period_end,
        past_due_since            = EXCLUDED.past_due_since,
        last_stripe_event_created = greatest(public.subscriptions.last_stripe_event_created, EXCLUDED.last_stripe_event_created),
        updated_at                = timezone('utc', now());

  UPDATE public.billing_webhook_events
     SET status = 'processed',
         processed_at = timezone('utc', now())
   WHERE id = p_event_id;

  RETURN 'processed';
END $$;

REVOKE ALL ON FUNCTION public.claim_billing_webhook_event(text, text, text, jsonb),
  public.complete_billing_webhook_event(text, text),
  public.apply_stripe_subscription_state(text, bigint, boolean, text, uuid, text, text, text, text, timestamptz, timestamptz, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_billing_webhook_event(text, text, text, jsonb),
  public.complete_billing_webhook_event(text, text),
  public.apply_stripe_subscription_state(text, bigint, boolean, text, uuid, text, text, text, text, timestamptz, timestamptz, boolean)
  TO service_role;

-- ---------------------------------------------------------------------
-- 17.4 Server-side quota enforcement: clients, listings, seats & collaborators
-- ---------------------------------------------------------------------

-- Active clients cap (blocks new insert or soft-delete restore when >= cap; edits/deletes allowed)
CREATE OR REPLACE FUNCTION private.client_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_cap    bigint;
  v_active int;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;
  v_cap := private.entitlement(NEW.workspace_id, 'max_active_clients');
  IF v_cap <> -1 THEN
    SELECT count(*) INTO v_active
      FROM public.clients
     WHERE workspace_id = NEW.workspace_id
       AND deleted_at IS NULL
       AND id <> NEW.id;
    IF v_active >= v_cap THEN
      RAISE EXCEPTION 'Active client limit reached for this plan (% clients)', v_cap USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER clients_quota
  BEFORE INSERT OR UPDATE OF deleted_at ON public.clients
  FOR EACH ROW EXECUTE FUNCTION private.client_quota_guard();

-- Published marketplace listings cap (drafts/edits/unpublishing allowed; publishing blocked when >= cap)
CREATE OR REPLACE FUNCTION private.listing_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_cap bigint;
  v_pub int;
BEGIN
  IF NOT NEW.is_published THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.is_published THEN
    RETURN NEW;
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;
  v_cap := private.entitlement(NEW.workspace_id, 'max_published_listings');
  IF v_cap <> -1 THEN
    SELECT count(*) INTO v_pub
      FROM public.marketplace_listings
     WHERE workspace_id = NEW.workspace_id
       AND is_published = true
       AND id <> NEW.id;
    IF v_pub >= v_cap THEN
      RAISE EXCEPTION 'Published listing limit reached for this plan (% listings)', v_cap USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER listings_quota
  BEFORE INSERT OR UPDATE OF is_published ON public.marketplace_listings
  FOR EACH ROW EXECUTE FUNCTION private.listing_quota_guard();

-- Seat & collaborator caps: update member_before_write, create_workspace_invitation, accept_workspace_invitation
CREATE OR REPLACE FUNCTION private.member_before_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_type      text;
  v_cap       bigint;
  v_used      int;
  v_accept_id uuid := NULLIF(current_setting('motif.accepting_invite_id', true), '')::uuid;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.workspace_id <> OLD.workspace_id OR NEW.user_id <> OLD.user_id
                           OR NEW.client_id IS DISTINCT FROM OLD.client_id) THEN
    RAISE EXCEPTION 'Only the role of a membership can change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;

  SELECT type INTO v_type FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;

  IF v_type = 'personal' THEN
    IF TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = NEW.workspace_id) THEN
      RAISE EXCEPTION 'Personal workspaces are locked to 1 member' USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.role <> 'owner' THEN
      RAISE EXCEPTION 'Personal workspace owner cannot change' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- Prevent creating a second owner outside transfer_workspace_ownership()
  IF NEW.role = 'owner'
     AND coalesce(current_setting('motif.allow_owner_swap', true), '') <> 'on'
     AND EXISTS (SELECT 1 FROM public.workspace_members
                 WHERE workspace_id = NEW.workspace_id AND role = 'owner'
                   AND (TG_OP = 'INSERT' OR id <> OLD.id)) THEN
    RAISE EXCEPTION 'A workspace can have only one owner; use transfer_workspace_ownership()'
      USING ERRCODE = 'check_violation';
  END IF;

  -- Admin/member seats (owner + admin + member, plus pending admin/member invites)
  IF NEW.role IN ('owner','admin','member') AND (TG_OP = 'INSERT' OR OLD.role NOT IN ('owner','admin','member')) THEN
    v_cap := private.entitlement(NEW.workspace_id, 'max_seats');
    IF v_cap <> -1 THEN
      SELECT (SELECT count(*) FROM public.workspace_members
               WHERE workspace_id = NEW.workspace_id AND role IN ('owner','admin','member'))
           + (SELECT count(*) FROM public.workspace_invitations
               WHERE workspace_id = NEW.workspace_id AND status = 'pending' AND expires_at > now()
                 AND role IN ('admin','member') AND (v_accept_id IS NULL OR id <> v_accept_id))
        INTO v_used;
      IF v_used >= v_cap THEN
        RAISE EXCEPTION 'Seat limit reached for this plan (% seats)', v_cap USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;

  -- Collaborator allowance (separate from admin/member seats, includes pending collaborator invites)
  IF NEW.role = 'collaborator' AND (TG_OP = 'INSERT' OR OLD.role <> 'collaborator') THEN
    v_cap := private.entitlement(NEW.workspace_id, 'max_collaborators');
    IF v_cap <> -1 THEN
      SELECT (SELECT count(*) FROM public.workspace_members
               WHERE workspace_id = NEW.workspace_id AND role = 'collaborator')
           + (SELECT count(*) FROM public.workspace_invitations
               WHERE workspace_id = NEW.workspace_id AND status = 'pending' AND expires_at > now()
                 AND role = 'collaborator' AND (v_accept_id IS NULL OR id <> v_accept_id))
        INTO v_used;
      IF v_used >= v_cap THEN
        RAISE EXCEPTION 'Collaborator limit reached for this plan (% collaborators)', v_cap USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.role = 'owner' AND NEW.role <> 'owner'
     AND NOT EXISTS (SELECT 1 FROM public.workspace_members
                     WHERE workspace_id = OLD.workspace_id AND role = 'owner' AND id <> OLD.id) THEN
    RAISE EXCEPTION 'A workspace must keep at least one owner' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.create_workspace_invitation(
  p_workspace_id UUID, p_email TEXT, p_role TEXT, p_client_id UUID DEFAULT NULL)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid     uuid := (SELECT auth.uid());
  v_email   text := lower(trim(p_email));
  v_token   text;
  v_cap     bigint;
  v_used    int;
  v_ws      public.workspaces;
  v_invitee uuid;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.workspace_members
        WHERE workspace_id = p_workspace_id AND user_id = v_uid AND role IN ('owner','admin')) THEN
    RAISE EXCEPTION 'Only owners and admins can invite' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Lock workspace row to serialize concurrent invitation reservations
  SELECT * INTO v_ws FROM public.workspaces WHERE id = p_workspace_id FOR UPDATE;
  IF NOT FOUND OR v_ws.type <> 'studio' THEN
    RAISE EXCEPTION 'Personal workspaces cannot have other members';
  END IF;
  IF p_role NOT IN ('admin','member','collaborator','client_reviewer') THEN
    RAISE EXCEPTION 'Invalid role';
  END IF;

  IF p_role IN ('admin','member') THEN
    v_cap := private.entitlement(p_workspace_id, 'max_seats');
    IF v_cap <> -1 THEN
      SELECT (SELECT count(*) FROM public.workspace_members
               WHERE workspace_id = p_workspace_id AND role IN ('owner','admin','member'))
           + (SELECT count(*) FROM public.workspace_invitations
               WHERE workspace_id = p_workspace_id AND status = 'pending' AND expires_at > now()
                 AND role IN ('admin','member') AND email <> v_email)
        INTO v_used;
      IF v_used >= v_cap THEN
        RAISE EXCEPTION 'Seat limit reached for this plan (% seats)', v_cap USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  ELSIF p_role = 'collaborator' THEN
    v_cap := private.entitlement(p_workspace_id, 'max_collaborators');
    IF v_cap <> -1 THEN
      SELECT (SELECT count(*) FROM public.workspace_members
               WHERE workspace_id = p_workspace_id AND role = 'collaborator')
           + (SELECT count(*) FROM public.workspace_invitations
               WHERE workspace_id = p_workspace_id AND status = 'pending' AND expires_at > now()
                 AND role = 'collaborator' AND email <> v_email)
        INTO v_used;
      IF v_used >= v_cap THEN
        RAISE EXCEPTION 'Collaborator limit reached for this plan (% collaborators)', v_cap USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;

  IF p_role = 'client_reviewer' THEN
    IF private.entitlement(p_workspace_id, 'client_portals') < 1 THEN
      RAISE EXCEPTION 'Client review portals require a paid Studio plan' USING ERRCODE = 'check_violation';
    END IF;
    IF p_client_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.clients
          WHERE id = p_client_id AND workspace_id = p_workspace_id AND deleted_at IS NULL) THEN
      RAISE EXCEPTION 'client_reviewer invitations need a valid client in this workspace';
    END IF;
  ELSE
    p_client_id := NULL;
  END IF;

  UPDATE public.workspace_invitations SET status = 'revoked'
   WHERE workspace_id = p_workspace_id AND email = v_email AND status = 'pending';

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  INSERT INTO public.workspace_invitations (workspace_id, email, role, client_id, token_hash, invited_by, expires_at)
  VALUES (p_workspace_id, v_email, p_role, p_client_id,
          encode(extensions.digest(convert_to(v_token, 'UTF8'), 'sha256'), 'hex'),
          v_uid, now() + interval '7 days');

  SELECT id INTO v_invitee FROM public.profiles WHERE email = v_email;
  IF v_invitee IS NOT NULL THEN
    INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
    VALUES (v_invitee, p_workspace_id, 'invite_received', 'You were invited to ' || v_ws.name,
            'Join as ' || p_role || '.', '/invitations');
  END IF;
  RETURN v_token;
END $$;

CREATE OR REPLACE FUNCTION public.accept_workspace_invitation(p_token TEXT)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_email text := lower((SELECT auth.jwt()) ->> 'email');
  v_inv   public.workspace_invitations;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege'; END IF;
  SELECT * INTO v_inv FROM public.workspace_invitations
   WHERE token_hash = encode(extensions.digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex') FOR UPDATE;
  IF NOT FOUND OR v_inv.status <> 'pending' THEN RAISE EXCEPTION 'Invitation is invalid or no longer pending'; END IF;
  IF v_inv.expires_at < now() THEN
    UPDATE public.workspace_invitations SET status = 'expired' WHERE id = v_inv.id;
    RAISE EXCEPTION 'Invitation has expired';
  END IF;
  IF v_email IS DISTINCT FROM v_inv.email THEN
    RAISE EXCEPTION 'This invitation was sent to a different email address' USING ERRCODE = 'insufficient_privilege';
  END IF;

  PERFORM set_config('motif.accepting_invite_id', v_inv.id::text, true);
  INSERT INTO public.workspace_members (workspace_id, user_id, role, client_id)
  VALUES (v_inv.workspace_id, v_uid, v_inv.role, v_inv.client_id);
  UPDATE public.workspace_invitations SET status = 'accepted' WHERE id = v_inv.id;
  RETURN v_inv.workspace_id;
END $$;
