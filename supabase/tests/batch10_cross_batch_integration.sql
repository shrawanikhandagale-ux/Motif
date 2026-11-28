-- =====================================================================
-- MOTIF Batch 10 Cross-Batch Integration & Security SQL Tests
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
  u_own  uuid := gen_random_uuid();
  u_mem  uuid := gen_random_uuid();
  u_rev  uuid := gen_random_uuid();
  v_ws   uuid;
  v_cli  uuid;
  v_proj uuid;
  v_del  uuid;
  v_tok  text;
  v_exp  jsonb;
  v_sync jsonb;
  v_chk  record;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b10own@test.dev', '{"full_name":"B10 Own"}', now(), now()),
    (u_mem, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b10mem@test.dev', '{"full_name":"B10 Mem"}', now(), now()),
    (u_rev, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b10rev@test.dev', '{"full_name":"B10 Rev"}', now(), now());

  -- Studio + active paid plan
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B10 Studio', 'b10-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  -- Add member + client + reviewer
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'B10 Client', 'Design', 'active', 'c@b10.dev') RETURNING id INTO v_cli;

  v_tok := public.create_workspace_invitation(v_ws, 'b10mem@test.dev', 'member');
  PERFORM pg_temp.act_as(u_mem, 'b10mem@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b10rev@test.dev', 'client_reviewer', v_cli);
  PERFORM pg_temp.act_as(u_rev, 'b10rev@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Create project, deliverable, staff note, submission
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  v_proj := public.create_project_from_brief(v_ws, 'B10 Proj');
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_cli, v_proj, 'B10 Deliv', 'B10 Client', 'Doing') RETURNING id INTO v_del;
  INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
  VALUES (v_del, v_ws, 'CONFIDENTIAL_B10_STAFF_NOTE', u_own);

  PERFORM pg_temp.act_as(u_mem, 'b10mem@test.dev');
  PERFORM public.submit_deliverable_for_review(v_del, '{}'::uuid[], 'v1 ready');

  -- 1. Staff note never leaks in reviewer export or owner notifications
  PERFORM pg_temp.act_as(u_rev, 'b10rev@test.dev');
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'deliverable_staff_notes') = 0, 'reviewer export excludes staff notes');
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  PERFORM pg_temp.assert(
    NOT EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_own AND body LIKE '%CONFIDENTIAL_B10_STAFF_NOTE%'),
    'notifications never contain staff note'
  );

  -- 2. Soft-deleted project blocks offline sync updates and disappears from export
  PERFORM public.soft_delete('projects', v_proj);
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'projects') = 0, 'deleted project excluded from export');

  BEGIN
    v_sync := public.sync_offline_mutation(
      v_ws, 'b10-sync-del-proj', 'project', 'update', v_proj, jsonb_build_object('title', 'Resurrected'), NULL::timestamptz, false
    );
    RAISE EXCEPTION 'ASSERTION FAILED: offline sync accepted deleted project update';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'ASSERTION FAILED:%' THEN RAISE; END IF;
  END;

  -- 3. Removed member loses export access and offline sync access
  PERFORM pg_temp.act_as_service();
  DELETE FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_mem;
  PERFORM pg_temp.act_as(u_mem, 'b10mem@test.dev');
  v_exp := public.get_user_data_export(v_ws, 100, 0);
  PERFORM pg_temp.assert(jsonb_array_length(v_exp -> 'workspaces') = 0, 'removed member export empty');
  BEGIN
    v_sync := public.sync_offline_mutation(
      v_ws, 'b10-sync-removed', 'content_post', 'create', gen_random_uuid(), jsonb_build_object('title', 'X', 'channel', 'instagram', 'scheduled_date', '2026-12-01'), NULL::timestamptz, false
    );
    RAISE EXCEPTION 'ASSERTION FAILED: removed member offline sync succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'ASSERTION FAILED:%' THEN RAISE; END IF;
  END;

  -- 4. Ownership transfer unblocks sole-owner check
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  -- Re-add u_mem as admin and transfer ownership
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.workspace_members (workspace_id, user_id, role) VALUES (v_ws, u_mem, 'admin');
  PERFORM pg_temp.act_as(u_own, 'b10own@test.dev');
  PERFORM public.transfer_workspace_ownership(v_ws, u_mem);
  PERFORM pg_temp.act_as_service();
  SELECT * INTO v_chk FROM public.check_account_deletable(u_own);
  PERFORM pg_temp.assert(v_chk.can_delete = true, 'transferred owner is deletable');
END $$;

ROLLBACK;
SELECT 'Batch 10 cross-batch integration SQL tests passed' AS result;
