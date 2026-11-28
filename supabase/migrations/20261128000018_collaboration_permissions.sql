-- =====================================================================
-- MOTIF v2.1 :: 18 Collaboration, Invitations, Permission Audit & Email Outbox (Batch 5)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 18.1 Expand workspace_invitations status to include 'declined'
--      and close direct authenticated INSERT on public.assets
-- ---------------------------------------------------------------------
ALTER TABLE public.workspace_invitations
  DROP CONSTRAINT IF EXISTS workspace_invitations_status_check;
ALTER TABLE public.workspace_invitations
  ADD CONSTRAINT workspace_invitations_status_check
  CHECK (status IN ('pending', 'accepted', 'revoked', 'declined', 'expired'));

-- All authenticated asset creation must go through Batch 3 reserve_asset_upload -> commit_asset_upload
REVOKE INSERT ON public.assets FROM authenticated;
DROP POLICY IF EXISTS assets_insert ON public.assets;

-- ---------------------------------------------------------------------
-- 18.2 Immutable permission & invitation audit log
-- ---------------------------------------------------------------------
CREATE TABLE public.workspace_permission_audit_logs (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id   UUID NOT NULL, -- no FK cascade so immutable logs never block workspace deletion
  actor_id       UUID,
  action         TEXT NOT NULL CHECK (action IN (
    'member_role_changed', 'member_removed',
    'invite_created', 'invite_accepted', 'invite_revoked', 'invite_declined'
  )),
  target_user_id UUID,
  target_email   TEXT,
  old_role       TEXT,
  new_role       TEXT,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE INDEX perm_audit_ws_time_idx
  ON public.workspace_permission_audit_logs (workspace_id, created_at DESC);

ALTER TABLE public.workspace_permission_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.workspace_permission_audit_logs FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.workspace_permission_audit_logs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.workspace_permission_audit_logs TO authenticated;
GRANT ALL ON public.workspace_permission_audit_logs TO service_role;

CREATE POLICY perm_audit_select ON public.workspace_permission_audit_logs
  FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE TRIGGER perm_audit_immutable BEFORE UPDATE OR DELETE ON public.workspace_permission_audit_logs
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();

-- ---------------------------------------------------------------------
-- 18.3 Durable invitation email outbox (Resend worker, service_role only)
-- ---------------------------------------------------------------------
CREATE TABLE public.invitation_email_jobs (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  invitation_id   UUID NOT NULL REFERENCES public.workspace_invitations(id) ON DELETE CASCADE,
  workspace_id    UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  recipient_email TEXT NOT NULL,
  workspace_name  TEXT NOT NULL,
  role            TEXT NOT NULL,
  invite_token    TEXT,
  status          TEXT NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending', 'processing', 'sent', 'failed')),
  attempts        INT NOT NULL DEFAULT 0,
  max_attempts    INT NOT NULL DEFAULT 5,
  next_run_at     TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  locked_at       TIMESTAMPTZ,
  last_error      TEXT,
  sent_at         TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  UNIQUE (invitation_id)
);

CREATE INDEX invitation_email_jobs_poll_idx
  ON public.invitation_email_jobs (status, next_run_at)
  WHERE status IN ('pending', 'processing');

ALTER TABLE public.invitation_email_jobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invitation_email_jobs FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.invitation_email_jobs FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.invitation_email_jobs TO service_role;

-- ---------------------------------------------------------------------
-- 18.4 Harden invitation RPCs (atomic outbox enqueue + consistent lock ordering)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_workspace_invitation(
  p_workspace_id UUID, p_email TEXT, p_role TEXT, p_client_id UUID DEFAULT NULL)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid     uuid := (SELECT auth.uid());
  v_email   text := lower(trim(coalesce(p_email, '')));
  v_token   text;
  v_cap     bigint;
  v_used    int;
  v_ws      public.workspaces;
  v_invitee uuid;
  v_inv_id  uuid;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.workspace_members
        WHERE workspace_id = p_workspace_id AND user_id = v_uid AND role IN ('owner','admin')) THEN
    RAISE EXCEPTION 'Only owners and admins can invite' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' OR char_length(v_email) > 320 THEN
    RAISE EXCEPTION 'Invalid email address' USING ERRCODE = 'check_violation';
  END IF;

  -- Lock workspace row FIRST to prevent AB-BA deadlocks with accept/revoke/decline
  SELECT * INTO v_ws FROM public.workspaces WHERE id = p_workspace_id FOR UPDATE;
  IF NOT FOUND OR v_ws.type <> 'studio' THEN
    RAISE EXCEPTION 'Personal workspaces cannot have other members' USING ERRCODE = 'check_violation';
  END IF;
  IF p_role NOT IN ('admin','member','collaborator','client_reviewer') THEN
    RAISE EXCEPTION 'Invalid role' USING ERRCODE = 'check_violation';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.workspace_members m
    JOIN public.profiles p ON p.id = m.user_id
    WHERE m.workspace_id = p_workspace_id AND lower(p.email) = v_email
  ) THEN
    RAISE EXCEPTION 'User is already a member of this workspace' USING ERRCODE = 'check_violation';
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
      RAISE EXCEPTION 'client_reviewer invitations need a valid client in this workspace' USING ERRCODE = 'check_violation';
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
          v_uid, now() + interval '7 days')
  RETURNING id INTO v_inv_id;

  -- Atomically enqueue durable email delivery job in the same transaction
  INSERT INTO public.invitation_email_jobs (
    invitation_id, workspace_id, recipient_email, workspace_name, role, invite_token
  ) VALUES (
    v_inv_id, p_workspace_id, v_email, v_ws.name, p_role, v_token
  );

  SELECT id INTO v_invitee FROM public.profiles WHERE lower(email) = v_email;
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
  v_email text := lower(trim(coalesce((SELECT auth.jwt()) ->> 'email', '')));
  v_ws_id uuid;
  v_inv   public.workspace_invitations;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege'; END IF;
  IF p_token IS NULL OR char_length(trim(p_token)) = 0 THEN
    RAISE EXCEPTION 'Invitation is invalid or no longer pending' USING ERRCODE = 'check_violation';
  END IF;

  -- Look up workspace_id without locking, then lock workspace BEFORE invitation (matches create/revoke order)
  SELECT workspace_id INTO v_ws_id
    FROM public.workspace_invitations
   WHERE token_hash = encode(extensions.digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex');
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation is invalid or no longer pending' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = v_ws_id FOR UPDATE;

  SELECT * INTO v_inv FROM public.workspace_invitations
   WHERE token_hash = encode(extensions.digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
     FOR UPDATE;

  IF NOT FOUND OR v_inv.status <> 'pending' THEN
    RAISE EXCEPTION 'Invitation is invalid or no longer pending' USING ERRCODE = 'check_violation';
  END IF;

  IF v_inv.expires_at < now() THEN
    UPDATE public.workspace_invitations SET status = 'expired' WHERE id = v_inv.id;
    RAISE EXCEPTION 'Invitation has expired' USING ERRCODE = 'check_violation';
  END IF;
  IF v_email IS DISTINCT FROM v_inv.email THEN
    RAISE EXCEPTION 'This invitation was sent to a different email address' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = v_inv.workspace_id AND user_id = v_uid) THEN
    RAISE EXCEPTION 'Already a member of this workspace' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM set_config('motif.accepting_invite_id', v_inv.id::text, true);
  INSERT INTO public.workspace_members (workspace_id, user_id, role, client_id)
  VALUES (v_inv.workspace_id, v_uid, v_inv.role, v_inv.client_id);
  UPDATE public.workspace_invitations SET status = 'accepted' WHERE id = v_inv.id;
  RETURN v_inv.workspace_id;
END $$;

CREATE OR REPLACE FUNCTION public.revoke_workspace_invitation(p_invitation_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_ws_id uuid;
  v_inv   public.workspace_invitations;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege'; END IF;

  SELECT workspace_id INTO v_ws_id FROM public.workspace_invitations WHERE id = p_invitation_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found or not pending' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = v_ws_id FOR UPDATE;
  SELECT * INTO v_inv FROM public.workspace_invitations WHERE id = p_invitation_id FOR UPDATE;

  IF NOT FOUND OR v_inv.status <> 'pending' THEN
    RAISE EXCEPTION 'Invitation not found or not pending' USING ERRCODE = 'check_violation';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.workspace_members m
                 WHERE m.workspace_id = v_inv.workspace_id AND m.user_id = v_uid AND m.role IN ('owner','admin')) THEN
    RAISE EXCEPTION 'Only owners and admins can revoke invitations' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.workspace_invitations SET status = 'revoked' WHERE id = v_inv.id;
END $$;

CREATE OR REPLACE FUNCTION public.decline_workspace_invitation(p_invitation_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_email text := lower(trim(coalesce((SELECT auth.jwt()) ->> 'email', '')));
  v_ws_id uuid;
  v_inv   public.workspace_invitations;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege'; END IF;

  SELECT workspace_id INTO v_ws_id FROM public.workspace_invitations WHERE id = p_invitation_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found or not pending' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = v_ws_id FOR UPDATE;
  SELECT * INTO v_inv FROM public.workspace_invitations WHERE id = p_invitation_id FOR UPDATE;

  IF NOT FOUND OR v_inv.status <> 'pending' THEN
    RAISE EXCEPTION 'Invitation not found or not pending' USING ERRCODE = 'check_violation';
  END IF;
  IF v_email IS DISTINCT FROM v_inv.email THEN
    RAISE EXCEPTION 'Only the invited email can decline this invitation' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.workspace_invitations SET status = 'declined' WHERE id = v_inv.id;
END $$;

REVOKE ALL ON FUNCTION public.decline_workspace_invitation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decline_workspace_invitation(uuid) TO authenticated;

-- ---------------------------------------------------------------------
-- 18.5 Permission audit triggers, stale-token cleanup & role-change pruning
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.member_after_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor uuid := (SELECT auth.uid());
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.project_assignees WHERE workspace_id = OLD.workspace_id AND user_id = OLD.user_id;
    IF EXISTS (SELECT 1 FROM public.workspaces WHERE id = OLD.workspace_id) THEN
      PERFORM private.refresh_seat_count(OLD.workspace_id);
      INSERT INTO public.workspace_permission_audit_logs (workspace_id, actor_id, action, target_user_id, old_role)
      VALUES (OLD.workspace_id, v_actor, 'member_removed', OLD.user_id, OLD.role);
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.role = 'collaborator' AND NEW.role <> 'collaborator' THEN
    DELETE FROM public.project_assignees WHERE workspace_id = NEW.workspace_id AND user_id = NEW.user_id;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.role IS DISTINCT FROM NEW.role THEN
    INSERT INTO public.workspace_permission_audit_logs (workspace_id, actor_id, action, target_user_id, old_role, new_role)
    VALUES (NEW.workspace_id, v_actor, 'member_role_changed', NEW.user_id, OLD.role, NEW.role);
  END IF;

  PERFORM private.refresh_seat_count(NEW.workspace_id);
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.invitation_after_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor  uuid := (SELECT auth.uid());
  v_action text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO public.workspace_permission_audit_logs (workspace_id, actor_id, action, target_email, new_role)
    VALUES (NEW.workspace_id, v_actor, 'invite_created', NEW.email, NEW.role);
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.status = 'pending' AND NEW.status <> 'pending' THEN
    -- Cancel any pending/processing email job and scrub raw invite_token immediately
    UPDATE public.invitation_email_jobs
       SET invite_token = NULL,
           status       = CASE WHEN status IN ('pending', 'processing') THEN 'failed' ELSE status END,
           locked_at    = NULL,
           last_error   = CASE WHEN status IN ('pending', 'processing')
                               THEN 'Invitation ' || NEW.status || ' before delivery'
                               ELSE last_error END
     WHERE invitation_id = NEW.id;

    IF NEW.status IN ('accepted', 'revoked', 'declined') THEN
      v_action := 'invite_' || NEW.status;
      INSERT INTO public.workspace_permission_audit_logs (workspace_id, actor_id, action, target_email, new_role)
      VALUES (NEW.workspace_id, v_actor, v_action, NEW.email, NEW.role);
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER invitations_audit_after_write
  AFTER INSERT OR UPDATE OF status ON public.workspace_invitations
  FOR EACH ROW EXECUTE FUNCTION private.invitation_after_write();

-- ---------------------------------------------------------------------
-- 18.6 Tighten collaborator & soft-deleted project RLS
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS members_select ON public.workspace_members;
CREATE POLICY members_select ON public.workspace_members FOR SELECT TO authenticated
  USING (
    user_id = (SELECT auth.uid())
    OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
    OR (
      role IN ('owner','admin','member','collaborator')
      AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['collaborator']))
    )
  );

DROP POLICY IF EXISTS assets_select ON public.assets;
CREATE POLICY assets_select ON public.assets FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND EXISTS (SELECT 1 FROM public.projects p WHERE p.id = project_id AND p.deleted_at IS NULL)
    AND (
      workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
      OR project_id IN (SELECT private.my_assigned_project_ids())
    )
  );

DROP POLICY IF EXISTS deliverables_select ON public.deliverables;
CREATE POLICY deliverables_select ON public.deliverables FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND (project_id IS NULL OR EXISTS (SELECT 1 FROM public.projects p WHERE p.id = project_id AND p.deleted_at IS NULL))
    AND (
      workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
      OR project_id IN (SELECT private.my_assigned_project_ids())
      OR (status = 'In Review' AND (workspace_id, client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))
    )
  );

-- ---------------------------------------------------------------------
-- 18.7 Outbox claim & completion RPCs (service_role only)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_invitation_email_job_by_token(p_token TEXT)
RETURNS SETOF public.invitation_email_jobs LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.invitation_email_jobs j
     SET status = 'processing',
         locked_at = timezone('utc', now())
    FROM public.workspace_invitations i
   WHERE j.invitation_id = i.id
     AND i.token_hash = encode(extensions.digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
     AND i.status = 'pending'
     AND i.expires_at > timezone('utc', now())
     AND j.status = 'pending'
  RETURNING j.*;
$$;

CREATE OR REPLACE FUNCTION public.claim_invitation_email_jobs(p_batch INT DEFAULT 10)
RETURNS SETOF public.invitation_email_jobs LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  -- Scrub/cancel any jobs whose invitation is no longer pending or already expired
  UPDATE public.invitation_email_jobs j
     SET status = 'failed',
         invite_token = NULL,
         locked_at = NULL,
         last_error = 'Invitation expired or no longer pending'
    FROM public.workspace_invitations i
   WHERE j.invitation_id = i.id
     AND j.status IN ('pending', 'processing')
     AND (i.status <> 'pending' OR i.expires_at <= timezone('utc', now()));

  RETURN QUERY
  UPDATE public.invitation_email_jobs j
     SET status = 'processing',
         locked_at = timezone('utc', now())
   WHERE j.id IN (
     SELECT ej.id
       FROM public.invitation_email_jobs ej
       JOIN public.workspace_invitations wi ON wi.id = ej.invitation_id
      WHERE wi.status = 'pending'
        AND wi.expires_at > timezone('utc', now())
        AND (
          (ej.status = 'pending' AND ej.next_run_at <= timezone('utc', now()))
          OR (ej.status = 'processing' AND ej.locked_at < timezone('utc', now()) - interval '10 minutes')
        )
      ORDER BY ej.next_run_at
      LIMIT greatest(1, least(coalesce(p_batch, 10), 50))
      FOR UPDATE OF ej SKIP LOCKED
   )
  RETURNING j.*;
END $$;

CREATE OR REPLACE FUNCTION public.complete_invitation_email_job(
  p_job_id    UUID,
  p_success   BOOLEAN,
  p_error     TEXT DEFAULT NULL,
  p_permanent BOOLEAN DEFAULT false
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_job public.invitation_email_jobs%ROWTYPE;
BEGIN
  SELECT * INTO v_job FROM public.invitation_email_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;

  IF p_success THEN
    UPDATE public.invitation_email_jobs
       SET status = 'sent',
           invite_token = NULL,
           sent_at = timezone('utc', now()),
           locked_at = NULL,
           last_error = NULL
     WHERE id = v_job.id;
  ELSIF NOT coalesce(p_permanent, false) AND (v_job.attempts + 1 < v_job.max_attempts) THEN
    UPDATE public.invitation_email_jobs
       SET status = 'pending',
           attempts = v_job.attempts + 1,
           locked_at = NULL,
           last_error = left(p_error, 1000),
           next_run_at = timezone('utc', now()) + (interval '30 seconds' * power(2, v_job.attempts))
     WHERE id = v_job.id;
  ELSE
    UPDATE public.invitation_email_jobs
       SET status = 'failed',
           invite_token = NULL, -- clear raw token on permanent failure
           attempts = v_job.attempts + 1,
           locked_at = NULL,
           last_error = left(p_error, 1000)
     WHERE id = v_job.id;
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.claim_invitation_email_job_by_token(text),
  public.claim_invitation_email_jobs(int),
  public.complete_invitation_email_job(uuid, boolean, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_invitation_email_job_by_token(text),
  public.claim_invitation_email_jobs(int),
  public.complete_invitation_email_job(uuid, boolean, text, boolean) TO service_role;
