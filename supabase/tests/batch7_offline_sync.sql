-- =====================================================================
-- MOTIF Batch 7 Offline Sync & Optimistic Concurrency SQL Tests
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
  v_del   uuid;
  v_p1    uuid := gen_random_uuid();
  v_chk1  uuid := gen_random_uuid();
  v_post1 uuid := gen_random_uuid();
  v_tok   text;
  v_res   jsonb;
  v_res2  jsonb;
  v_ts1   timestamptz;
  i       int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b7own@test.dev', '{"full_name":"B7 Own"}', now(), now()),
    (u_col,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b7col@test.dev', '{"full_name":"B7 Col"}', now(), now()),
    (u_rev,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b7rev@test.dev', '{"full_name":"B7 Rev"}', now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b7oth@test.dev', '{"full_name":"B7 Oth"}', now(), now());

  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B7 Studio', 'b7-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'B7 Client', 'Design', 'active', 'c@b7.dev') RETURNING id INTO v_cli;

  v_tok := public.create_workspace_invitation(v_ws, 'b7col@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_col, 'b7col@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b7rev@test.dev', 'client_reviewer', v_cli);
  PERFORM pg_temp.act_as(u_rev, 'b7rev@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- 1. Online-only entity rejected
  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_bad', 'client', 'create', gen_random_uuid(), '{"name":"X"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: online-only entity synced';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- 2. Offline project create + idempotent retry
  v_res := public.sync_offline_mutation(
    v_ws, 'k_proj_1', 'project', 'create', v_p1,
    '{"title":"Offline Proj","summary":"Draft","status":"draft"}'::jsonb
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'project create synced');
  v_ts1 := (v_res ->> 'updated_at')::timestamptz;

  v_res2 := public.sync_offline_mutation(
    v_ws, 'k_proj_1', 'project', 'create', v_p1,
    '{"title":"Offline Proj","summary":"Draft","status":"draft"}'::jsonb
  );
  PERFORM pg_temp.assert(v_res2 = v_res, 'duplicate idempotency_key returns exact receipt');

  -- 3. Optimistic conflict detection & force overwrite
  PERFORM pg_temp.act_as_service();
  UPDATE public.projects SET title = 'Server Newer Title' WHERE id = v_p1;

  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  v_res := public.sync_offline_mutation(
    v_ws, 'k_proj_upd_stale', 'project', 'update', v_p1,
    '{"title":"Stale Local Title"}'::jsonb, v_ts1 - interval '5 seconds', false
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'conflict', 'stale updated_at returns conflict');
  PERFORM pg_temp.assert((v_res -> 'server_record' ->> 'title') = 'Server Newer Title', 'conflict preserves server record');
  PERFORM pg_temp.assert((SELECT title FROM public.projects WHERE id = v_p1) = 'Server Newer Title', 'server data not overwritten');

  v_res := public.sync_offline_mutation(
    v_ws, 'k_proj_upd_force', 'project', 'update', v_p1,
    '{"title":"Resolved Local Title"}'::jsonb, (v_res ->> 'server_updated_at')::timestamptz, true
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'force overwrite synced');

  -- 4. Content post, checklist item, deliverable staff note
  v_res := public.sync_offline_mutation(
    v_ws, 'k_post_1', 'content_post', 'create', v_post1,
    '{"title":"Offline Post","channel":"Instagram","status":"idea"}'::jsonb
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'content_post synced');

  v_res := public.sync_offline_mutation(
    v_ws, 'k_chk_1', 'checklist_item', 'create', v_chk1,
    jsonb_build_object('project_id', v_p1, 'title', 'Logo SVG', 'is_completed', false)
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'checklist_item synced');

  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_cli, v_p1, 'Deliv', 'B7 Client', 'Doing') RETURNING id INTO v_del;

  v_res := public.sync_offline_mutation(
    v_ws, 'k_note_1', 'deliverable_staff_note', 'update', v_del,
    '{"notes":"Internal offline margin note"}'::jsonb
  );
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'deliverable_staff_note synced');

  -- 5. Role & cross-workspace enforcement + reauthorization on receipt replay
  PERFORM pg_temp.act_as(u_col, 'b7col@test.dev');
  -- Unassigned collaborator rejected
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_col_un', 'checklist_item', 'update', v_chk1, '{"is_completed":true}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: unassigned collaborator synced checklist';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Assign collaborator -> can toggle completion, cannot edit title or staff notes or content posts
  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  PERFORM public.assign_project_member(v_p1, u_col);
  PERFORM pg_temp.act_as(u_col, 'b7col@test.dev');
  v_res := public.sync_offline_mutation(v_ws, 'k_col_chk', 'checklist_item', 'update', v_chk1, '{"is_completed":true}'::jsonb);
  PERFORM pg_temp.assert(v_res ->> 'status' = 'synced', 'assigned collaborator toggled checklist');

  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_col_note', 'deliverable_staff_note', 'update', v_del, '{"notes":"hack"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator synced staff note';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Client reviewer & cross-workspace user rejected
  PERFORM pg_temp.act_as(u_rev, 'b7rev@test.dev');
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_rev_proj', 'project', 'update', v_p1, '{"title":"rev"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: reviewer synced project';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  PERFORM pg_temp.act_as(u_other, 'b7oth@test.dev');
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_oth_proj', 'project', 'update', v_p1, '{"title":"oth"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: outsider synced project';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Soft-deleted project rejects sync update
  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  PERFORM public.soft_delete('projects', v_p1);
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_del_proj', 'project', 'update', v_p1, '{"title":"after del"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: soft-deleted project updated via sync';
  EXCEPTION WHEN no_data_found THEN NULL; END;

  -- Reauthorization on receipt replay after member removal
  PERFORM public.unassign_project_member(v_p1, u_col);
  DELETE FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_col;
  PERFORM pg_temp.act_as(u_col, 'b7col@test.dev');
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_col_chk', 'checklist_item', 'update', v_chk1, '{"is_completed":true}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: removed user replayed receipt';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Free plan quota enforced during sync (5 active projects max)
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'free', plan = 'free' WHERE id = v_ws;
  PERFORM pg_temp.act_as(u_own, 'b7own@test.dev');
  FOR i IN 1..5 LOOP
    PERFORM public.sync_offline_mutation(v_ws, 'k_q_' || i, 'project', 'create', gen_random_uuid(), jsonb_build_object('title', 'Q' || i));
  END LOOP;
  BEGIN
    PERFORM public.sync_offline_mutation(v_ws, 'k_q_6', 'project', 'create', gen_random_uuid(), '{"title":"Q6"}'::jsonb);
    RAISE EXCEPTION 'ASSERTION FAILED: offline sync bypassed project quota';
  EXCEPTION WHEN check_violation THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 7 offline sync SQL tests passed' AS result;
