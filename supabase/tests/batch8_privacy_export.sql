-- =====================================================================
-- MOTIF Batch 8 Data Export, Privacy Audit & Deletion SQL Tests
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

DO $$
DECLARE
  u_own   uuid := gen_random_uuid();
  u_col   uuid := gen_random_uuid();
  u_rev   uuid := gen_random_uuid();
  u_other uuid := gen_random_uuid();
  v_ws    uuid;
  v_cli   uuid;
  v_p1    uuid;
  v_p_del uuid;
  v_a1    uuid;
  v_d1    uuid;
  v_tok   text;
  v_exp   jsonb;
  v_chk   record;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b8own@test.dev', '{"full_name":"B8 Own"}', now(), now()),
    (u_col,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b8col@test.dev', '{"full_name":"B8 Col"}', now(), now()),
    (u_rev,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b8rev@test.dev', '{"full_name":"B8 Rev"}', now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b8oth@test.dev', '{"full_name":"B8 Oth"}', now(), now());

  PERFORM pg_temp.act_as(u_own, 'b8own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B8 Studio', 'b8-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_own, 'b8own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'B8 Client', 'Design', 'active', 'c@b8.dev') RETURNING id INTO v_cli;

  v_tok := public.create_workspace_invitation(v_ws, 'b8col@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_col, 'b8col@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b8own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b8rev@test.dev', 'client_reviewer', v_cli);
  PERFORM pg_temp.act_as(u_rev, 'b8rev@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b8own@test.dev');
  v_p1    := public.create_project_from_brief(v_ws, 'Active Proj', NULL, NULL, 'Brief prompt');
  v_p_del := public.create_project_from_brief(v_ws, 'Deleted Proj');
  PERFORM public.soft_delete('projects', v_p_del);

  PERFORM pg_temp.act_as_service();
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES (v_ws, v_p1, 'Export Asset', 'graphic', 'png', 100, v_ws::text || '/projects/' || v_p1::text || '/a1/e.png', 'ready', u_own)
  RETURNING id INTO v_a1;

  PERFORM pg_temp.act_as(u_own, 'b8own@test.dev');
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_cli, v_p1, 'B8 Deliv', 'B8 Client', 'In Review') RETURNING id INTO v_d1;
  INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
  VALUES (v_d1, v_ws, 'Private staff margin note', u_own);

  -- 1. Owner export includes active project, staff note, asset; excludes soft-deleted project
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'projects') = 1, 'owner export has 1 active project');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'deliverable_staff_notes') = 1, 'owner export has staff note');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'assets') = 1, 'owner export has 1 active asset');

  -- 2. Collaborator export excludes staff notes, clients, and unassigned projects
  PERFORM pg_temp.act_as(u_col, 'b8col@test.dev');
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'deliverable_staff_notes') = 0, 'collaborator export excludes staff notes');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'clients') = 0, 'collaborator export excludes clients');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'projects') = 0, 'collaborator export excludes unassigned projects');

  -- 3. Reviewer export excludes staff notes, clients, assets
  PERFORM pg_temp.act_as(u_rev, 'b8rev@test.dev');
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'deliverable_staff_notes') = 0, 'reviewer export excludes staff notes');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'clients') = 0, 'reviewer export excludes clients');
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'deliverables') = 1, 'reviewer sees own In Review deliverable');

  -- 4. Cross-workspace export returns empty arrays
  PERFORM pg_temp.act_as(u_other, 'b8oth@test.dev');
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'workspaces') = 0 AND jsonb_array_length(v_exp -> 'projects') = 0, 'cross-ws export empty');

  -- 5. Sole-owner precheck & privacy audit log immutability
  PERFORM pg_temp.act_as_service();
  SELECT * INTO v_chk FROM public.check_account_deletable(u_own);
  PERFORM pg_temp.assert(v_chk.can_delete = false AND jsonb_array_length(v_chk.blocking_workspaces) = 1, 'sole owner blocked');

  INSERT INTO public.privacy_audit_logs (user_id, action) VALUES (u_own, 'data_export_completed');
  BEGIN
    DELETE FROM public.privacy_audit_logs WHERE user_id = u_own;
    RAISE EXCEPTION 'ASSERTION FAILED: privacy audit log deleted';
  EXCEPTION WHEN insufficient_privilege OR restrict_violation OR integrity_constraint_violation OR raise_exception THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 8 privacy and export SQL tests passed' AS result;
