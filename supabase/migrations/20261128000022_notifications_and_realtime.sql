-- =====================================================================
-- MOTIF v2.1 :: 22 Notifications, Preferences & Realtime (Batch 9)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 22.1 Extend public.notifications (additive)
-- ---------------------------------------------------------------------
ALTER TABLE public.notifications
  ADD COLUMN IF NOT EXISTS entity_type TEXT,
  ADD COLUMN IF NOT EXISTS entity_id   UUID,
  ADD COLUMN IF NOT EXISTS dedupe_key  TEXT,
  ADD COLUMN IF NOT EXISTS read_at     TIMESTAMPTZ;

GRANT UPDATE (read_at) ON public.notifications TO authenticated;

ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications
  ADD CONSTRAINT notifications_type_check CHECK (type IN (
    'invite_received',
    'invite_accepted',
    'invite_declined',
    'invite_revoked',
    'project_assigned',
    'project_unassigned',
    'deliverable_submitted',
    'deliverable_review_ready',
    'review_feedback_posted',
    'inquiry_received',
    'billing_updated',
    'system_alert'
  ));

CREATE UNIQUE INDEX IF NOT EXISTS notifications_user_dedupe_uq
  ON public.notifications (user_id, dedupe_key)
  WHERE dedupe_key IS NOT NULL;

ALTER TABLE public.notifications REPLICA IDENTITY FULL;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications'
     ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.notifications;
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- 22.2 Notification preferences (optional categories; essential alerts locked on)
-- ---------------------------------------------------------------------
CREATE TABLE public.notification_preferences (
  user_id             UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  in_app_invitations  BOOLEAN NOT NULL DEFAULT true,
  in_app_projects     BOOLEAN NOT NULL DEFAULT true,
  in_app_deliverables BOOLEAN NOT NULL DEFAULT true,
  in_app_marketplace  BOOLEAN NOT NULL DEFAULT true,
  email_digest        BOOLEAN NOT NULL DEFAULT true,
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

ALTER TABLE public.notification_preferences ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notification_preferences FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.notification_preferences FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.notification_preferences TO authenticated;
GRANT ALL ON public.notification_preferences TO service_role;

CREATE POLICY notification_prefs_own ON public.notification_preferences
  FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));

-- ---------------------------------------------------------------------
-- 22.3 Internal notification emitter (validates recipient + preferences + dedupe)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.emit_notification(
  p_user_id      UUID,
  p_workspace_id UUID,
  p_type         TEXT,
  p_title        TEXT,
  p_body         TEXT,
  p_action_url   TEXT,
  p_entity_type  TEXT DEFAULT NULL,
  p_entity_id    UUID DEFAULT NULL,
  p_dedupe_key   TEXT DEFAULT NULL
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_prefs public.notification_preferences;
  v_id    UUID;
BEGIN
  IF p_user_id IS NULL THEN
    RETURN NULL;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user_id) THEN
    RETURN NULL;
  END IF;

  IF p_workspace_id IS NOT NULL AND p_type NOT IN ('invite_received', 'invite_revoked') THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.workspace_members
       WHERE workspace_id = p_workspace_id AND user_id = p_user_id
    ) THEN
      RETURN NULL;
    END IF;
  END IF;

  -- Check optional user preferences; essential billing_updated & system_alert cannot be disabled
  SELECT * INTO v_prefs FROM public.notification_preferences WHERE user_id = p_user_id;
  IF FOUND THEN
    IF p_type IN ('invite_received', 'invite_accepted', 'invite_declined', 'invite_revoked')
       AND NOT v_prefs.in_app_invitations THEN
      RETURN NULL;
    ELSIF p_type IN ('project_assigned', 'project_unassigned')
       AND NOT v_prefs.in_app_projects THEN
      RETURN NULL;
    ELSIF p_type IN ('deliverable_submitted', 'deliverable_review_ready', 'review_feedback_posted')
       AND NOT v_prefs.in_app_deliverables THEN
      RETURN NULL;
    ELSIF p_type = 'inquiry_received'
       AND NOT v_prefs.in_app_marketplace THEN
      RETURN NULL;
    END IF;
  END IF;

  INSERT INTO public.notifications (
    user_id, workspace_id, type, title, body, action_url, entity_type, entity_id, dedupe_key
  ) VALUES (
    p_user_id,
    p_workspace_id,
    p_type,
    left(coalesce(p_title, ''), 160),
    left(coalesce(p_body, ''), 300),
    coalesce(p_action_url, '/'),
    p_entity_type,
    p_entity_id,
    p_dedupe_key
  )
  ON CONFLICT (user_id, dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING
  RETURNING id INTO v_id;

  RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 22.4 User-facing notification & preference RPCs (SECURITY INVOKER)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_notifications(
  p_limit       INT DEFAULT 20,
  p_offset      INT DEFAULT 0,
  p_unread_only BOOLEAN DEFAULT false
)
RETURNS JSONB LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' STABLE AS $$
DECLARE
  v_uid    uuid := (SELECT auth.uid());
  v_lim    int  := greatest(1, least(coalesce(p_limit, 20), 100));
  v_off    int  := greatest(0, coalesce(p_offset, 0));
  v_items  jsonb;
  v_unread bigint;
  v_total  bigint;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT count(*) INTO v_unread
    FROM public.notifications
   WHERE user_id = v_uid AND is_read = false;

  SELECT count(*) INTO v_total
    FROM public.notifications
   WHERE user_id = v_uid AND (NOT coalesce(p_unread_only, false) OR is_read = false);

  SELECT coalesce(jsonb_agg(to_jsonb(n) ORDER BY n.created_at DESC, n.id DESC), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT id, workspace_id, type, title, body, action_url, entity_type, entity_id, is_read, read_at, created_at
        FROM public.notifications
       WHERE user_id = v_uid
         AND (NOT coalesce(p_unread_only, false) OR is_read = false)
       ORDER BY created_at DESC, id DESC
       LIMIT v_lim OFFSET v_off
    ) n;

  RETURN jsonb_build_object(
    'items', v_items,
    'unread_count', v_unread,
    'total_count', v_total,
    'has_more', (v_off + v_lim) < v_total,
    'limit', v_lim,
    'offset', v_off
  );
END $$;

CREATE OR REPLACE FUNCTION public.get_unread_notification_count()
RETURNS BIGINT LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' STABLE AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN (SELECT count(*) FROM public.notifications WHERE user_id = v_uid AND is_read = false);
END $$;

CREATE OR REPLACE FUNCTION public.mark_notification_read(p_notification_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.notifications
     SET is_read = true,
         read_at = coalesce(read_at, timezone('utc', now()))
   WHERE id = p_notification_id AND user_id = v_uid;

  RETURN FOUND;
END $$;

CREATE OR REPLACE FUNCTION public.mark_all_notifications_read(p_workspace_id UUID DEFAULT NULL)
RETURNS INT LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_cnt int;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.notifications
     SET is_read = true,
         read_at = timezone('utc', now())
   WHERE user_id = v_uid
     AND is_read = false
     AND (p_workspace_id IS NULL OR workspace_id = p_workspace_id);

  GET DIAGNOSTICS v_cnt = ROW_COUNT;
  RETURN v_cnt;
END $$;

CREATE OR REPLACE FUNCTION public.dismiss_notification(p_notification_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  DELETE FROM public.notifications
   WHERE id = p_notification_id AND user_id = v_uid;

  RETURN FOUND;
END $$;

CREATE OR REPLACE FUNCTION public.get_notification_preferences()
RETURNS public.notification_preferences LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' STABLE AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_row public.notification_preferences;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_row FROM public.notification_preferences WHERE user_id = v_uid;
  IF NOT FOUND THEN
    v_row.user_id := v_uid;
    v_row.in_app_invitations := true;
    v_row.in_app_projects := true;
    v_row.in_app_deliverables := true;
    v_row.in_app_marketplace := true;
    v_row.email_digest := true;
    v_row.updated_at := timezone('utc', now());
  END IF;
  RETURN v_row;
END $$;

CREATE OR REPLACE FUNCTION public.update_notification_preferences(
  p_in_app_invitations  BOOLEAN DEFAULT NULL,
  p_in_app_projects     BOOLEAN DEFAULT NULL,
  p_in_app_deliverables BOOLEAN DEFAULT NULL,
  p_in_app_marketplace  BOOLEAN DEFAULT NULL,
  p_email_digest        BOOLEAN DEFAULT NULL
)
RETURNS public.notification_preferences LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid());
  v_row public.notification_preferences;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO public.notification_preferences (
    user_id, in_app_invitations, in_app_projects, in_app_deliverables, in_app_marketplace, email_digest, updated_at
  ) VALUES (
    v_uid,
    coalesce(p_in_app_invitations, true),
    coalesce(p_in_app_projects, true),
    coalesce(p_in_app_deliverables, true),
    coalesce(p_in_app_marketplace, true),
    coalesce(p_email_digest, true),
    timezone('utc', now())
  )
  ON CONFLICT (user_id) DO UPDATE SET
    in_app_invitations  = coalesce(p_in_app_invitations,  public.notification_preferences.in_app_invitations),
    in_app_projects     = coalesce(p_in_app_projects,     public.notification_preferences.in_app_projects),
    in_app_deliverables = coalesce(p_in_app_deliverables, public.notification_preferences.in_app_deliverables),
    in_app_marketplace  = coalesce(p_in_app_marketplace,  public.notification_preferences.in_app_marketplace),
    email_digest        = coalesce(p_email_digest,        public.notification_preferences.email_digest),
    updated_at          = timezone('utc', now())
  RETURNING * INTO v_row;

  RETURN v_row;
END $$;

REVOKE ALL ON FUNCTION
  public.list_notifications(int, int, boolean),
  public.get_unread_notification_count(),
  public.mark_notification_read(uuid),
  public.mark_all_notifications_read(uuid),
  public.dismiss_notification(uuid),
  public.get_notification_preferences(),
  public.update_notification_preferences(boolean, boolean, boolean, boolean, boolean)
FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION
  public.list_notifications(int, int, boolean),
  public.get_unread_notification_count(),
  public.mark_notification_read(uuid),
  public.mark_all_notifications_read(uuid),
  public.dismiss_notification(uuid),
  public.get_notification_preferences(),
  public.update_notification_preferences(boolean, boolean, boolean, boolean, boolean)
TO authenticated;

-- ---------------------------------------------------------------------
-- 22.5 Event coverage triggers (additive, transactional, idempotent)
-- ---------------------------------------------------------------------

-- A. Workspace invitation accepted / revoked
CREATE OR REPLACE FUNCTION private.notify_invitation_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_ws_name text;
  v_invitee uuid;
BEGIN
  IF OLD.status = 'pending' AND NEW.status IN ('accepted', 'revoked') THEN
    SELECT name INTO v_ws_name FROM public.workspaces WHERE id = NEW.workspace_id;

    IF NEW.status = 'accepted' THEN
      PERFORM private.emit_notification(
        NEW.invited_by,
        NEW.workspace_id,
        'invite_accepted',
        'Invitation accepted',
        'A workspace invitation for ' || coalesce(v_ws_name, 'your studio') || ' was accepted.',
        '/workspaces/' || NEW.workspace_id || '/members',
        'workspace_invitation',
        NEW.id,
        'inv_acc:' || NEW.id
      );
    ELSIF NEW.status = 'revoked' THEN
      SELECT id INTO v_invitee FROM public.profiles WHERE lower(email) = lower(NEW.email);
      IF v_invitee IS NOT NULL THEN
        PERFORM private.emit_notification(
          v_invitee,
          NEW.workspace_id,
          'invite_revoked',
          'Invitation revoked',
          'Your invitation to ' || coalesce(v_ws_name, 'a studio') || ' was revoked.',
          '/invitations',
          'workspace_invitation',
          NEW.id,
          'inv_rev:' || NEW.id
        );
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER workspace_invitations_notify_status
  AFTER UPDATE OF status ON public.workspace_invitations
  FOR EACH ROW EXECUTE FUNCTION private.notify_invitation_status();

-- B. Project unassignment
CREATE OR REPLACE FUNCTION private.notify_project_unassign()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_title text;
BEGIN
  IF OLD.user_id = coalesce(v_uid, '00000000-0000-0000-0000-000000000000'::uuid) THEN
    RETURN OLD;
  END IF;

  SELECT title INTO v_title
    FROM public.projects
   WHERE id = OLD.project_id AND deleted_at IS NULL;

  IF FOUND THEN
    PERFORM private.emit_notification(
      OLD.user_id,
      OLD.workspace_id,
      'project_unassigned',
      'Removed from project',
      'You were unassigned from ' || v_title || '.',
      '/workspaces/' || OLD.workspace_id || '/projects',
      'project',
      OLD.project_id,
      'proj_unassign:' || OLD.project_id || ':' || OLD.user_id || ':' || to_char(timezone('utc', now()), 'YYYYMMDDHH24MI')
    );
  END IF;
  RETURN OLD;
END $$;

CREATE TRIGGER project_assignees_notify_unassign
  AFTER DELETE ON public.project_assignees
  FOR EACH ROW EXECUTE FUNCTION private.notify_project_unassign();

-- C. Deliverable submission (notifies workspace owner/admins; never exposes staff notes)
CREATE OR REPLACE FUNCTION private.notify_deliverable_submission()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_deliv public.deliverables;
  v_rec   record;
BEGIN
  SELECT * INTO v_deliv
    FROM public.deliverables
   WHERE id = NEW.deliverable_id AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  FOR v_rec IN
    SELECT m.user_id
      FROM public.workspace_members m
     WHERE m.workspace_id = NEW.workspace_id
       AND m.role IN ('owner', 'admin')
       AND m.user_id <> coalesce(NEW.submitted_by, '00000000-0000-0000-0000-000000000000'::uuid)
  LOOP
    PERFORM private.emit_notification(
      v_rec.user_id,
      NEW.workspace_id,
      'deliverable_submitted',
      'Deliverable submitted: ' || v_deliv.title,
      'Submission v' || NEW.version_number || ' was posted.',
      '/workspaces/' || NEW.workspace_id || '/deliverables/' || v_deliv.id,
      'deliverable',
      v_deliv.id,
      'deliv_sub:' || NEW.id
    );
  END LOOP;
  RETURN NEW;
END $$;

CREATE TRIGGER deliverable_submissions_notify
  AFTER INSERT ON public.deliverable_submissions
  FOR EACH ROW EXECUTE FUNCTION private.notify_deliverable_submission();

-- D. Billing / subscription status & plan changes (essential; cannot be muted)
CREATE OR REPLACE FUNCTION private.notify_subscription_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_rec record;
  v_msg text;
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status = NEW.status AND OLD.plan_id = NEW.plan_id THEN
    RETURN NEW;
  END IF;

  v_msg := 'Plan ' || NEW.plan_id || ' is now ' || NEW.status || '.';

  IF NEW.owner_type = 'user' THEN
    PERFORM private.emit_notification(
      NEW.owner_id,
      NULL,
      'billing_updated',
      'Subscription status updated',
      v_msg,
      '/settings/billing',
      'subscription',
      NEW.id,
      'sub:' || NEW.id || ':' || NEW.status || ':' || NEW.plan_id
    );
  ELSIF NEW.owner_type = 'workspace' THEN
    FOR v_rec IN
      SELECT m.user_id
        FROM public.workspace_members m
       WHERE m.workspace_id = NEW.owner_id AND m.role = 'owner'
    LOOP
      PERFORM private.emit_notification(
        v_rec.user_id,
        NEW.owner_id,
        'billing_updated',
        'Studio subscription updated',
        v_msg,
        '/workspaces/' || NEW.owner_id || '/billing',
        'subscription',
        NEW.id,
        'sub:' || NEW.id || ':' || NEW.status || ':' || NEW.plan_id || ':' || v_rec.user_id
      );
    END LOOP;
  END IF;

  RETURN NEW;
END $$;

CREATE TRIGGER subscriptions_notify_change
  AFTER INSERT OR UPDATE OF status, plan_id ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION private.notify_subscription_change();
