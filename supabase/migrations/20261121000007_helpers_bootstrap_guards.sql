-- =====================================================================
-- MOTIF v2.1 :: 07 RLS helpers, auth bootstrap, tenant guards, workspace/invite RPCs
-- All SECURITY DEFINER functions: owner postgres (BYPASSRLS), search_path = '', fully qualified.
-- =====================================================================
ALTER DEFAULT PRIVILEGES IN SCHEMA private REVOKE ALL ON FUNCTIONS FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 7.1 Spec helpers (row-level form), used by storage policies and triggers
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.is_workspace_member(ws_id UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public.workspace_members
                 WHERE workspace_id = ws_id AND user_id = (SELECT auth.uid()));
$$;

CREATE OR REPLACE FUNCTION private.get_workspace_role(ws_id UUID)
RETURNS TEXT LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT role FROM public.workspace_members
  WHERE workspace_id = ws_id AND user_id = (SELECT auth.uid()) LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION private.is_project_assignee(p_id UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public.project_assignees
                 WHERE project_id = p_id AND user_id = (SELECT auth.uid()));
$$;

CREATE OR REPLACE FUNCTION private.is_client_reviewer_for_deliverable(d_id UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.deliverables d
    JOIN public.workspace_members wm ON wm.workspace_id = d.workspace_id AND wm.user_id = (SELECT auth.uid())
    WHERE d.id = d_id AND d.status = 'In Review' AND d.deleted_at IS NULL
      AND wm.role = 'client_reviewer' AND wm.client_id = d.client_id);
$$;

-- ---------------------------------------------------------------------
-- 7.2 Set-returning helpers (v2.1 performance upgrade).
-- `col IN (SELECT private.my_workspace_ids(...))` is an UNCORRELATED subplan: Postgres
-- evaluates it once per statement instead of once per row. This is what keeps RLS cheap
-- on large tables.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.my_workspace_ids(roles TEXT[] DEFAULT NULL)
RETURNS SETOF UUID LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT workspace_id FROM public.workspace_members
  WHERE user_id = (SELECT auth.uid()) AND (roles IS NULL OR role = ANY (roles));
$$;

-- Projects a *collaborator* is explicitly assigned to (re-verifies they are still a member)
CREATE OR REPLACE FUNCTION private.my_assigned_project_ids()
RETURNS SETOF UUID LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT pa.project_id FROM public.project_assignees pa
  JOIN public.workspace_members wm
    ON wm.workspace_id = pa.workspace_id AND wm.user_id = pa.user_id AND wm.role = 'collaborator'
  WHERE pa.user_id = (SELECT auth.uid());
$$;

CREATE OR REPLACE FUNCTION private.my_reviewer_scope()
RETURNS TABLE (workspace_id UUID, client_id UUID) LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT wm.workspace_id, wm.client_id FROM public.workspace_members wm
  WHERE wm.user_id = (SELECT auth.uid()) AND wm.role = 'client_reviewer';
$$;

CREATE OR REPLACE FUNCTION private.shares_workspace_with(other UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.workspace_members a
    JOIN public.workspace_members b ON b.workspace_id = a.workspace_id
    WHERE a.user_id = (SELECT auth.uid()) AND b.user_id = other
      AND a.role IN ('owner','admin','member','collaborator')
      AND b.role IN ('owner','admin','member','collaborator'));
$$;

-- Entitlements ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.entitlement(ws_id UUID, key TEXT)
RETURNS BIGINT LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT coalesce((SELECT fe.entitlement_value FROM public.workspaces w
                   JOIN public.feature_entitlements fe ON fe.plan_id = w.plan_id AND fe.feature_key = key
                   WHERE w.id = ws_id), 0);
$$;   -- -1 means unlimited

-- ---------------------------------------------------------------------
-- 7.3 Auth bootstrap: auth.users -> profile + Personal Workspace (+ owner membership via trigger)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_email  text := coalesce(lower(NEW.email), NEW.id::text || '@no-email.motif.invalid');
  v_name   text := coalesce(NULLIF(trim(NEW.raw_user_meta_data ->> 'full_name'), ''),
                            NULLIF(trim(NEW.raw_user_meta_data ->> 'name'), ''),
                            split_part(v_email, '@', 1));
  v_base   text := regexp_replace(lower(coalesce(NULLIF(NEW.raw_user_meta_data ->> 'handle', ''), split_part(v_email, '@', 1))),
                                  '[^a-z0-9_]', '', 'g');
  v_handle text;
BEGIN
  IF char_length(v_base) < 3 THEN v_base := rpad(v_base, 3, 'x'); END IF;
  v_base := left(v_base, 24);
  v_handle := v_base;
  WHILE EXISTS (SELECT 1 FROM public.profiles WHERE handle = v_handle) LOOP
    v_handle := v_base || '_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 4);
  END LOOP;

  INSERT INTO public.profiles (id, email, full_name, handle)
  VALUES (NEW.id, v_email, v_name, v_handle);

  INSERT INTO public.workspaces (name, slug, type, created_by)
  VALUES (v_name || '''s Workspace',
          'p-' || replace(v_handle, '_', '-') || '-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 6),
          'personal', NEW.id);
  RETURN NEW;
END $$;

CREATE TRIGGER on_auth_user_created AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION private.handle_new_user();

CREATE OR REPLACE FUNCTION private.sync_profile_email()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.email IS NOT NULL THEN
    UPDATE public.profiles SET email = lower(NEW.email) WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER on_auth_user_email_changed AFTER UPDATE OF email ON auth.users
  FOR EACH ROW WHEN (OLD.email IS DISTINCT FROM NEW.email) EXECUTE FUNCTION private.sync_profile_email();

-- Account deletion: remove the Personal Workspace; refuse if user is sole owner of a studio
CREATE OR REPLACE FUNCTION private.on_profile_delete()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.workspace_members m JOIN public.workspaces w ON w.id = m.workspace_id
    WHERE m.user_id = OLD.id AND m.role = 'owner' AND w.type = 'studio'
      AND NOT EXISTS (SELECT 1 FROM public.workspace_members o
                      WHERE o.workspace_id = m.workspace_id AND o.role = 'owner' AND o.user_id <> OLD.id)) THEN
    RAISE EXCEPTION 'Transfer or delete the studio workspaces you solely own before deleting this account'
      USING ERRCODE = 'restrict_violation';
  END IF;
  PERFORM set_config('motif.allow_personal_delete', 'on', true);
  DELETE FROM public.workspaces WHERE type = 'personal' AND created_by = OLD.id;
  RETURN OLD;
END $$;

CREATE TRIGGER profiles_before_delete BEFORE DELETE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION private.on_profile_delete();

-- ---------------------------------------------------------------------
-- 7.4 Workspace guards
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.workspace_after_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.created_by IS NOT NULL THEN
    INSERT INTO public.workspace_members (workspace_id, user_id, role) VALUES (NEW.id, NEW.created_by, 'owner');
  END IF;
  INSERT INTO public.usage_records (owner_type, owner_id, active_seats_count) VALUES ('workspace', NEW.id, 1)
    ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$;
CREATE TRIGGER workspaces_after_insert AFTER INSERT ON public.workspaces
  FOR EACH ROW EXECUTE FUNCTION private.workspace_after_insert();

CREATE OR REPLACE FUNCTION private.workspace_before_update()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NEW.type IS DISTINCT FROM OLD.type THEN
    RAISE EXCEPTION 'Workspace type is immutable' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  IF NEW.created_by IS DISTINCT FROM OLD.created_by AND OLD.type = 'personal' AND NEW.created_by IS NOT NULL THEN
    RAISE EXCEPTION 'Personal workspaces are non-transferable' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER workspaces_before_update BEFORE UPDATE ON public.workspaces
  FOR EACH ROW EXECUTE FUNCTION private.workspace_before_update();

CREATE OR REPLACE FUNCTION private.workspace_before_delete()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF OLD.type = 'personal' AND coalesce(current_setting('motif.allow_personal_delete', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Personal workspaces cannot be deleted' USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN OLD;
END $$;
CREATE TRIGGER workspaces_before_delete BEFORE DELETE ON public.workspaces
  FOR EACH ROW EXECUTE FUNCTION private.workspace_before_delete();

-- Seat accounting: seats = owner/admin/member (collaborators & client reviewers are free)
CREATE OR REPLACE FUNCTION private.refresh_seat_count(ws UUID)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  INSERT INTO public.usage_records (owner_type, owner_id, active_seats_count)
  SELECT 'workspace', ws, count(*) FROM public.workspace_members
  WHERE workspace_id = ws AND role IN ('owner','admin','member')
  ON CONFLICT (owner_type, owner_id) DO UPDATE
    SET active_seats_count = EXCLUDED.active_seats_count, updated_at = timezone('utc', now());
$$;

CREATE OR REPLACE FUNCTION private.member_before_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_type text; v_cap bigint; v_seats int;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.workspace_id <> OLD.workspace_id OR NEW.user_id <> OLD.user_id
                           OR NEW.client_id IS DISTINCT FROM OLD.client_id) THEN
    RAISE EXCEPTION 'Only the role of a membership can change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;

  -- serialise membership changes per workspace (prevents seat-limit races)
  SELECT type INTO v_type FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;

  IF v_type = 'personal' THEN
    IF TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = NEW.workspace_id) THEN
      RAISE EXCEPTION 'Personal workspaces are locked to 1 member' USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.role <> 'owner' THEN
      RAISE EXCEPTION 'Personal workspace owner cannot change' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF NEW.role IN ('owner','admin','member') AND (TG_OP = 'INSERT' OR OLD.role NOT IN ('owner','admin','member')) THEN
    v_cap := private.entitlement(NEW.workspace_id, 'max_seats');
    IF v_cap <> -1 THEN
      SELECT count(*) INTO v_seats FROM public.workspace_members
      WHERE workspace_id = NEW.workspace_id AND role IN ('owner','admin','member');
      IF v_seats >= v_cap THEN
        RAISE EXCEPTION 'Seat limit reached for this plan (% seats)', v_cap USING ERRCODE = 'check_violation';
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
CREATE TRIGGER members_before_write BEFORE INSERT OR UPDATE ON public.workspace_members
  FOR EACH ROW EXECUTE FUNCTION private.member_before_write();

CREATE OR REPLACE FUNCTION private.member_before_delete()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  -- Allow cascades from workspace deletion (workspace row already gone in this txn)
  IF OLD.role = 'owner' AND EXISTS (SELECT 1 FROM public.workspaces WHERE id = OLD.workspace_id)
     AND NOT EXISTS (SELECT 1 FROM public.workspace_members
                     WHERE workspace_id = OLD.workspace_id AND role = 'owner' AND id <> OLD.id) THEN
    RAISE EXCEPTION 'The last owner cannot leave; delete the workspace or transfer ownership first'
      USING ERRCODE = 'restrict_violation';
  END IF;
  RETURN OLD;
END $$;
CREATE TRIGGER members_before_delete BEFORE DELETE ON public.workspace_members
  FOR EACH ROW EXECUTE FUNCTION private.member_before_delete();

CREATE OR REPLACE FUNCTION private.member_after_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    -- leaving a workspace drops project assignments there
    DELETE FROM public.project_assignees WHERE workspace_id = OLD.workspace_id AND user_id = OLD.user_id;
    IF EXISTS (SELECT 1 FROM public.workspaces WHERE id = OLD.workspace_id) THEN
      PERFORM private.refresh_seat_count(OLD.workspace_id);
    END IF;
    RETURN OLD;
  END IF;
  PERFORM private.refresh_seat_count(NEW.workspace_id);
  RETURN NEW;
END $$;
CREATE TRIGGER members_after_change AFTER INSERT OR UPDATE OF role OR DELETE ON public.workspace_members
  FOR EACH ROW EXECUTE FUNCTION private.member_after_change();

-- Assignees must be collaborators/members of the same workspace
CREATE OR REPLACE FUNCTION private.assignee_before_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.workspace_members
                 WHERE workspace_id = NEW.workspace_id AND user_id = NEW.user_id
                   AND role IN ('owner','admin','member','collaborator')) THEN
    RAISE EXCEPTION 'Assignee must be a (non-client) member of the workspace' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER assignees_before_insert BEFORE INSERT ON public.project_assignees
  FOR EACH ROW EXECUTE FUNCTION private.assignee_before_insert();

-- ---------------------------------------------------------------------
-- 7.5 RPCs: studios and invitations (SECURITY DEFINER; explicit authorization inside)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_studio_workspace(p_name TEXT, p_slug TEXT)
RETURNS public.workspaces LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid()); v_ws public.workspaces;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege'; END IF;
  -- tunable anti-abuse cap on studios a single user can own
  IF (SELECT count(*) FROM public.workspace_members m JOIN public.workspaces w ON w.id = m.workspace_id
      WHERE m.user_id = v_uid AND m.role = 'owner' AND w.type = 'studio') >= 5 THEN
    RAISE EXCEPTION 'Studio workspace limit reached' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO public.workspaces (name, slug, type, created_by)
  VALUES (p_name, lower(p_slug), 'studio', v_uid) RETURNING * INTO v_ws;
  RETURN v_ws;
END $$;

CREATE OR REPLACE FUNCTION public.create_workspace_invitation(
  p_workspace_id UUID, p_email TEXT, p_role TEXT, p_client_id UUID DEFAULT NULL)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid uuid := (SELECT auth.uid()); v_email text := lower(trim(p_email)); v_token text;
  v_cap bigint; v_used int; v_ws public.workspaces; v_invitee uuid;
BEGIN
  IF v_uid IS NULL OR NOT EXISTS (SELECT 1 FROM public.workspace_members
        WHERE workspace_id = p_workspace_id AND user_id = v_uid AND role IN ('owner','admin')) THEN
    RAISE EXCEPTION 'Only owners and admins can invite' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT * INTO v_ws FROM public.workspaces WHERE id = p_workspace_id;
  IF v_ws.type <> 'studio' THEN RAISE EXCEPTION 'Personal workspaces cannot have other members'; END IF;
  IF p_role NOT IN ('admin','member','collaborator','client_reviewer') THEN RAISE EXCEPTION 'Invalid role'; END IF;

  IF p_role IN ('admin','member') THEN
    v_cap := private.entitlement(p_workspace_id, 'max_seats');
    IF v_cap <> -1 THEN
      SELECT (SELECT count(*) FROM public.workspace_members WHERE workspace_id = p_workspace_id AND role IN ('owner','admin','member'))
           + (SELECT count(*) FROM public.workspace_invitations WHERE workspace_id = p_workspace_id
                AND status = 'pending' AND role IN ('admin','member') AND email <> v_email)
        INTO v_used;
      IF v_used >= v_cap THEN
        RAISE EXCEPTION 'Seat limit reached for this plan (% seats)', v_cap USING ERRCODE = 'check_violation';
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

  -- re-inviting replaces the previous pending invite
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
  RETURN v_token;   -- raw token returned ONCE; only its SHA-256 is stored
END $$;

CREATE OR REPLACE FUNCTION public.accept_workspace_invitation(p_token TEXT)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid()); v_email text := lower((SELECT auth.jwt()) ->> 'email'); v_inv public.workspace_invitations;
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
  INSERT INTO public.workspace_members (workspace_id, user_id, role, client_id)
  VALUES (v_inv.workspace_id, v_uid, v_inv.role, v_inv.client_id);   -- seat/personal guards fire here
  UPDATE public.workspace_invitations SET status = 'accepted' WHERE id = v_inv.id;
  RETURN v_inv.workspace_id;
END $$;

CREATE OR REPLACE FUNCTION public.revoke_workspace_invitation(p_invitation_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid());
BEGIN
  UPDATE public.workspace_invitations i SET status = 'revoked'
   WHERE i.id = p_invitation_id AND i.status = 'pending'
     AND EXISTS (SELECT 1 FROM public.workspace_members m
                 WHERE m.workspace_id = i.workspace_id AND m.user_id = v_uid AND m.role IN ('owner','admin'));
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found or not permitted'; END IF;
END $$;

-- Soft delete (UPDATE ... RETURNING would fail the SELECT policy once deleted_at is set)
CREATE OR REPLACE FUNCTION public.soft_delete(p_table TEXT, p_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_uid uuid := (SELECT auth.uid()); v_ws uuid;
BEGIN
  IF p_table NOT IN ('projects','assets','clients','campaigns','deliverables') THEN
    RAISE EXCEPTION 'soft_delete not supported for %', p_table;
  END IF;
  EXECUTE format('SELECT workspace_id FROM public.%I WHERE id = $1 AND deleted_at IS NULL', p_table) INTO v_ws USING p_id;
  IF v_ws IS NULL OR NOT EXISTS (SELECT 1 FROM public.workspace_members
        WHERE workspace_id = v_ws AND user_id = v_uid AND role IN ('owner','admin')) THEN
    RAISE EXCEPTION 'Not found or not permitted' USING ERRCODE = 'insufficient_privilege';
  END IF;
  EXECUTE format('UPDATE public.%I SET deleted_at = now() WHERE id = $1', p_table) USING p_id;
END $$;

-- Entitlement snapshot for the UI (plan, caps, usage) in one round-trip
CREATE OR REPLACE FUNCTION public.get_workspace_entitlements(p_workspace_id UUID)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT jsonb_build_object(
    'plan_id', w.plan_id, 'plan', w.plan,
    'limits', coalesce((SELECT jsonb_object_agg(fe.feature_key, fe.entitlement_value)
                        FROM public.feature_entitlements fe WHERE fe.plan_id = w.plan_id), '{}'::jsonb),
    'usage', jsonb_build_object('storage_bytes_used', coalesce(u.storage_bytes_used, 0),
                                'active_seats_count', coalesce(u.active_seats_count, 0),
                                'posts_published_this_month', coalesce(u.posts_published_this_month, 0)))
  FROM public.workspaces w
  LEFT JOIN public.usage_records u ON u.owner_type = 'workspace' AND u.owner_id = w.id
  WHERE w.id = p_workspace_id
    AND EXISTS (SELECT 1 FROM public.workspace_members m WHERE m.workspace_id = w.id AND m.user_id = (SELECT auth.uid())
                AND m.role IN ('owner','admin','member'));
$$;

-- ---------------------------------------------------------------------
-- 7.6 Privileges on functions
-- ---------------------------------------------------------------------
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA private FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION
  private.is_workspace_member(uuid), private.get_workspace_role(uuid), private.is_project_assignee(uuid),
  private.is_client_reviewer_for_deliverable(uuid), private.my_workspace_ids(text[]),
  private.my_assigned_project_ids(), private.my_reviewer_scope(), private.shares_workspace_with(uuid),
  private.entitlement(uuid, text), private.is_platform_admin(), private.safe_uuid(text)
TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.create_studio_workspace(text, text), public.create_workspace_invitation(uuid, text, text, uuid),
  public.accept_workspace_invitation(text), public.revoke_workspace_invitation(uuid),
  public.soft_delete(text, uuid), public.get_workspace_entitlements(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_studio_workspace(text, text), public.create_workspace_invitation(uuid, text, text, uuid),
  public.accept_workspace_invitation(text), public.revoke_workspace_invitation(uuid),
  public.soft_delete(text, uuid), public.get_workspace_entitlements(uuid) TO authenticated;
