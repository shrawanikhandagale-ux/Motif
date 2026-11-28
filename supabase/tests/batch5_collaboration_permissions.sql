-- =====================================================================
-- MOTIF Batch 5 Collaboration, Invitations & Permissions SQL Tests
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.act_as(uid uuid, em text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'email', em, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.act_as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', '', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.assert(cond boolean, msg text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT coalesce(cond, false) THEN RAISE EXCEPTION 'ASSERTION FAILED: %', msg; END IF; END $$;

-- =====================================================================
-- 1. Invitation lifecycle, decline, already-member, replay & permission audit
-- =====================================================================
DO $$
DECLARE
  u_own  uuid := gen_random_uuid();
  u_m1   uuid := gen_random_uuid();
  u_m2   uuid := gen_random_uuid();
  u_m3   uuid := gen_random_uuid();
  v_ws   uuid;
  v_tok  text;
  v_tok2 text;
  v_inv  uuid;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5own@test.dev', '{"full_name":"B5 Own"}', now(), now()),
    (u_m1,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5m1@test.dev',  '{"full_name":"B5 M1"}',  now(), now()),
    (u_m2,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5m2@test.dev',  '{"full_name":"B5 M2"}',  now(), now()),
    (u_m3,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5m3@test.dev',  '{"full_name":"B5 M3"}',  now(), now());

  PERFORM pg_temp.act_as(u_own, 'b5own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B5 Studio', 'b5-studio');

  -- Invalid email rejected
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'not-an-email', 'member');
    RAISE EXCEPTION 'ASSERTION FAILED: invalid email allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Inviting already-member owner rejected
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'b5own@test.dev', 'member');
    RAISE EXCEPTION 'ASSERTION FAILED: existing member invite allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Invite m1 + m2 (reaches Free max_seats = 3: owner + 2)
  v_tok := public.create_workspace_invitation(v_ws, 'b5m1@test.dev', 'member');
  v_tok2 := public.create_workspace_invitation(v_ws, 'b5m2@test.dev', 'admin');

  -- 4th seat blocked while m1/m2 pending
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'b5m3@test.dev', 'member');
    RAISE EXCEPTION 'ASSERTION FAILED: 4th seat allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Wrong user cannot decline m1's invite
  SELECT id INTO v_inv FROM public.workspace_invitations WHERE workspace_id = v_ws AND email = 'b5m1@test.dev' AND status = 'pending';
  PERFORM pg_temp.act_as(u_m3, 'b5m3@test.dev');
  BEGIN
    PERFORM public.decline_workspace_invitation(v_inv);
    RAISE EXCEPTION 'ASSERTION FAILED: wrong email declined invite';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- m1 declines invite -> status = 'declined', slot freed, token cannot be accepted, email job scrubbed
  PERFORM pg_temp.act_as(u_m1, 'b5m1@test.dev');
  PERFORM public.decline_workspace_invitation(v_inv);
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT status FROM public.workspace_invitations WHERE id = v_inv) = 'declined', 'status=declined');
  PERFORM pg_temp.assert((SELECT status || '|' || coalesce(invite_token, 'NULL') FROM public.invitation_email_jobs WHERE invitation_id = v_inv) = 'failed|NULL', 'declined invite scrubs invite_token and cancels job');
  PERFORM pg_temp.act_as(u_m1, 'b5m1@test.dev');
  BEGIN
    PERFORM public.accept_workspace_invitation(v_tok);
    RAISE EXCEPTION 'ASSERTION FAILED: declined invite accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Now m3 can be invited into the freed seat!
  PERFORM pg_temp.act_as(u_own, 'b5own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b5m3@test.dev', 'member');
  PERFORM pg_temp.act_as(u_m3, 'b5m3@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Replay of accepted token rejected
  BEGIN
    PERFORM public.accept_workspace_invitation(v_tok);
    RAISE EXCEPTION 'ASSERTION FAILED: accepted token replayed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Role change & removal logged in workspace_permission_audit_logs
  PERFORM pg_temp.act_as(u_own, 'b5own@test.dev');
  UPDATE public.workspace_members SET role = 'admin' WHERE workspace_id = v_ws AND user_id = u_m3;
  DELETE FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_m3;

  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws AND action = 'invite_created') = 3, '3 invite_created logged');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws AND action = 'invite_declined') = 1, '1 invite_declined logged');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws AND action = 'invite_accepted') = 1, '1 invite_accepted logged');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws AND action = 'member_role_changed' AND old_role = 'member' AND new_role = 'admin') = 1, 'role change logged');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws AND action = 'member_removed' AND old_role = 'admin') = 1, 'member removal logged');

  -- Audit log is immutable
  BEGIN
    DELETE FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws;
    RAISE EXCEPTION 'ASSERTION FAILED: audit log deleted';
  EXCEPTION WHEN insufficient_privilege OR restrict_violation OR integrity_constraint_violation OR raise_exception THEN NULL; END;

  -- Studio workspace deletion succeeds without tripping perm_audit_immutable
  PERFORM pg_temp.act_as(u_own, 'b5own@test.dev');
  DELETE FROM public.workspaces WHERE id = v_ws;
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws) >= 6, 'audit log preserved after workspace delete');
END $$;

-- =====================================================================
-- 2. Collaborator isolation, reviewer revocation & soft-deleted project hiding
-- =====================================================================
DO $$
DECLARE
  u_own  uuid := gen_random_uuid();
  u_col  uuid := gen_random_uuid();
  u_rev  uuid := gen_random_uuid();
  v_ws   uuid;
  v_c1   uuid;
  v_p1   uuid;
  v_p2   uuid;
  v_a1   uuid;
  v_d1   uuid;
  v_tok  text;
  v_cnt  int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5iso_own@test.dev', '{"full_name":"Iso Own"}', now(), now()),
    (u_col, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5iso_col@test.dev', '{"full_name":"Iso Col"}', now(), now()),
    (u_rev, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b5iso_rev@test.dev', '{"full_name":"Iso Rev"}', now(), now());

  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B5 Iso Studio', 'b5-iso-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'Iso Client', 'Design', 'active', 'isoc@test.dev') RETURNING id INTO v_c1;

  v_tok := public.create_workspace_invitation(v_ws, 'b5iso_col@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_col, 'b5iso_col@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b5iso_rev@test.dev', 'client_reviewer', v_c1);
  PERFORM pg_temp.act_as(u_rev, 'b5iso_rev@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');
  INSERT INTO public.projects (workspace_id, title, status, created_by) VALUES (v_ws, 'Assigned Proj', 'in_progress', u_own) RETURNING id INTO v_p1;
  INSERT INTO public.projects (workspace_id, title, status, created_by) VALUES (v_ws, 'Secret Proj',   'in_progress', u_own) RETURNING id INTO v_p2;
  INSERT INTO public.project_assignees (workspace_id, project_id, user_id) VALUES (v_ws, v_p1, u_col);

  -- Direct authenticated INSERT into public.assets is blocked (even if caller sets motif.from_reservation GUC)
  PERFORM set_config('motif.from_reservation', 'on', true);
  BEGIN
    INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
    VALUES (v_ws, v_p1, 'Bypass Asset', 'graphic', 'png', 99999999, v_ws::text || '/projects/' || v_p1::text || '/evil/f.png', 'ready', u_own);
    RAISE EXCEPTION 'ASSERTION FAILED: direct authenticated assets insert allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM set_config('motif.from_reservation', '', true);

  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert(coalesce((SELECT storage_bytes_used FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws), 0) = 0, 'blocked direct insert did not inflate storage usage');
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES (v_ws, v_p1, 'P1 Asset', 'graphic', 'png', 100, v_ws::text || '/projects/' || v_p1::text || '/a1/f.png', 'ready', u_own)
  RETURNING id INTO v_a1;
  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');

  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_c1, v_p1, 'P1 Deliv', 'Iso Client', 'In Review') RETURNING id INTO v_d1;
  INSERT INTO public.deliverable_assets (deliverable_id, asset_id, workspace_id) VALUES (v_d1, v_a1, v_ws);

  -- Collaborator cannot see client_reviewer in workspace_members, nor Secret Proj, nor audit logs
  PERFORM pg_temp.act_as(u_col, 'b5iso_col@test.dev');
  SELECT count(*) INTO v_cnt FROM public.workspace_members WHERE workspace_id = v_ws AND role = 'client_reviewer';
  PERFORM pg_temp.assert(v_cnt = 0, 'collaborator cannot enumerate client_reviewer');
  SELECT count(*) INTO v_cnt FROM public.projects WHERE workspace_id = v_ws;
  PERFORM pg_temp.assert(v_cnt = 1, 'collaborator sees only assigned project');
  SELECT count(*) INTO v_cnt FROM public.workspace_permission_audit_logs WHERE workspace_id = v_ws;
  PERFORM pg_temp.assert(v_cnt = 0, 'collaborator cannot read permission audit logs');

  -- Collaborator cannot invite or complete assigned project
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'other@test.dev', 'collaborator');
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator invited';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    UPDATE public.projects SET status = 'completed' WHERE id = v_p1;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator completed project';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Soft-deleting parent project directly hides child assets & deliverables
  PERFORM pg_temp.act_as_service();
  UPDATE public.projects SET deleted_at = now() WHERE id = v_p1;
  PERFORM pg_temp.act_as(u_col, 'b5iso_col@test.dev');
  SELECT count(*) INTO v_cnt FROM public.assets WHERE id = v_a1;
  PERFORM pg_temp.assert(v_cnt = 0, 'soft-deleted project hides assets');
  PERFORM pg_temp.act_as(u_rev, 'b5iso_rev@test.dev');
  SELECT count(*) INTO v_cnt FROM public.deliverables WHERE id = v_d1;
  PERFORM pg_temp.assert(v_cnt = 0, 'soft-deleted project hides deliverables');

  -- Restore project, then revoke reviewer -> reviewer loses all access
  PERFORM pg_temp.act_as_service();
  UPDATE public.projects SET deleted_at = NULL WHERE id = v_p1;
  PERFORM pg_temp.act_as(u_own, 'b5iso_own@test.dev');
  DELETE FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_rev;

  PERFORM pg_temp.act_as(u_rev, 'b5iso_rev@test.dev');
  SELECT count(*) INTO v_cnt FROM public.deliverables WHERE id = v_d1;
  PERFORM pg_temp.assert(v_cnt = 0, 'revoked reviewer sees 0 deliverables');
  BEGIN
    PERFORM public.authorize_reviewer_asset_download(v_d1, v_a1);
    RAISE EXCEPTION 'ASSERTION FAILED: revoked reviewer downloaded asset';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 5 collaboration and permissions SQL tests passed' AS result;
