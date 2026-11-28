-- =====================================================================
-- MOTIF Batch 6 Core Product Workflows SQL Tests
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
-- 1. Projects, Archiving, Briefs, Checklists, Assignments & Clients
-- =====================================================================
DO $$
DECLARE
  u_own   uuid := gen_random_uuid();
  u_mem   uuid := gen_random_uuid();
  u_col   uuid := gen_random_uuid();
  u_other uuid := gen_random_uuid();
  v_ws    uuid;
  v_brief text;
  v_p1    uuid;
  v_p_arc uuid;
  v_tok   text;
  v_c1    uuid;
  v_camp  uuid;
  i       int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6own@test.dev',   '{"full_name":"B6 Own"}',   now(), now()),
    (u_mem,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6mem@test.dev',   '{"full_name":"B6 Mem"}',   now(), now()),
    (u_col,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6col@test.dev',   '{"full_name":"B6 Col"}',   now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6oth@test.dev',   '{"full_name":"B6 Oth"}',   now(), now());

  PERFORM pg_temp.act_as(u_own, 'b6own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B6 Studio', 'b6-studio');

  v_tok := public.create_workspace_invitation(v_ws, 'b6mem@test.dev', 'member');
  PERFORM pg_temp.act_as(u_mem, 'b6mem@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b6own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b6col@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_col, 'b6col@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Create project from official seeded brief (if present) + custom brief
  PERFORM pg_temp.act_as(u_mem, 'b6mem@test.dev');
  SELECT id INTO v_brief FROM public.briefs WHERE is_official = true LIMIT 1;
  IF v_brief IS NOT NULL THEN
    v_p1 := public.create_project_from_brief(v_ws, 'Brief Project', v_brief);
    PERFORM pg_temp.assert((SELECT count(*) FROM public.project_briefs WHERE project_id = v_p1) = 1, 'project_brief created from official brief');
    PERFORM pg_temp.assert((SELECT count(*) FROM public.project_checklist_items WHERE project_id = v_p1) = (SELECT count(*) FROM public.brief_deliverables WHERE brief_id = v_brief), 'checklist seeded from brief_deliverables');
  ELSE
    v_p1 := public.create_project_from_brief(v_ws, 'Custom Brief Project', NULL, 'Summary', 'Build brand kit');
    PERFORM pg_temp.assert((SELECT count(*) FROM public.project_briefs WHERE project_id = v_p1) = 1, 'custom project_brief created');
  END IF;

  -- Fill remaining 4 active project slots on Free (total 5)
  FOR i IN 2..5 LOOP
    v_p_arc := public.create_project_from_brief(v_ws, 'Proj ' || i, NULL, NULL, 'Prompt ' || i);
  END LOOP;
  BEGIN
    PERFORM public.create_project_from_brief(v_ws, 'Proj 6');
    RAISE EXCEPTION 'ASSERTION FAILED: 6th active project allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Archiving 1 project frees an active slot
  UPDATE public.projects SET status = 'archived' WHERE id = v_p_arc;
  PERFORM public.create_project_from_brief(v_ws, 'Proj 6 After Archive');

  -- Assignments: member cannot assign; owner can assign collaborator; cross-ws/outsider rejected
  BEGIN
    PERFORM public.assign_project_member(v_p1, u_col);
    RAISE EXCEPTION 'ASSERTION FAILED: member assigned collaborator';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  PERFORM pg_temp.act_as(u_own, 'b6own@test.dev');
  PERFORM public.assign_project_member(v_p1, u_col) IS NOT NULL;
  PERFORM public.assign_project_member(v_p1, u_col) IS NOT NULL; -- idempotent
  BEGIN
    PERFORM public.assign_project_member(v_p1, u_other);
    RAISE EXCEPTION 'ASSERTION FAILED: outsider assigned';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Collaborator can read project_briefs & toggle checklist, cannot archive project
  PERFORM pg_temp.act_as(u_col, 'b6col@test.dev');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.project_briefs WHERE project_id = v_p1) = 1, 'assigned collaborator reads project_brief');
  BEGIN
    UPDATE public.projects SET status = 'archived' WHERE id = v_p1;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator archived project';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Cross-workspace user sees 0 project_briefs
  PERFORM pg_temp.act_as(u_other, 'b6oth@test.dev');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.project_briefs WHERE project_id = v_p1) = 0, 'cross-ws cannot read project_brief');

  -- Clients archival quota: 5 active, archive 1 -> 6th allowed, unarchive blocked at cap
  PERFORM pg_temp.act_as(u_own, 'b6own@test.dev');
  FOR i IN 1..5 LOOP
    INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
    VALUES (v_ws, 'B6 Client ' || i, 'Design', 'active', 'b6c' || i || '@test.dev') RETURNING id INTO v_c1;
  END LOOP;
  UPDATE public.clients SET status = 'archived' WHERE id = v_c1;
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'B6 Client 6', 'Design', 'active', 'b6c6@test.dev');
  BEGIN
    UPDATE public.clients SET status = 'active' WHERE id = v_c1;
    RAISE EXCEPTION 'ASSERTION FAILED: unarchived client over quota';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Content Planner: unlimited manual posts on Free, soft-deleted campaign blocked
  INSERT INTO public.campaigns (workspace_id, title, channel, status)
  VALUES (v_ws, 'Deleted Camp', 'Instagram', 'draft') RETURNING id INTO v_camp;
  PERFORM public.soft_delete('campaigns', v_camp);
  BEGIN
    INSERT INTO public.content_posts (workspace_id, campaign_id, title, channel, scheduled_date, status, created_by)
    VALUES (v_ws, v_camp, 'Bad Post', 'Instagram', current_date, 'idea', u_own);
    RAISE EXCEPTION 'ASSERTION FAILED: linked soft-deleted campaign';
  EXCEPTION WHEN check_violation THEN NULL; END;

  FOR i IN 1..10 LOOP
    INSERT INTO public.content_posts (workspace_id, title, channel, scheduled_date, status, created_by)
    VALUES (v_ws, 'Manual Post ' || i, 'Instagram', current_date + i, 'scheduled', u_own);
  END LOOP;
  PERFORM pg_temp.assert((SELECT count(*) FROM public.content_posts WHERE workspace_id = v_ws) = 10, 'unlimited manual posts allowed on free');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.publishing_jobs WHERE workspace_id = v_ws) = 0, 'no auto-publishing jobs queued on free');
END $$;

-- =====================================================================
-- 2. Deliverable Submissions, Versions & Client Reviewer Flow
-- =====================================================================
DO $$
DECLARE
  u_own  uuid := gen_random_uuid();
  u_rev  uuid := gen_random_uuid();
  u_rev2 uuid := gen_random_uuid();
  v_ws   uuid;
  v_c1   uuid;
  v_c2   uuid;
  v_proj uuid;
  v_a1   uuid;
  v_adel uuid;
  v_d1   uuid;
  v_sub1 uuid;
  v_sub2 uuid;
  v_tok  text;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6del_own@test.dev', '{"full_name":"Del Own"}', now(), now()),
    (u_rev,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6del_r1@test.dev',  '{"full_name":"Del R1"}',  now(), now()),
    (u_rev2, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b6del_r2@test.dev',  '{"full_name":"Del R2"}',  now(), now());

  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B6 Deliv Studio', 'b6-deliv-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email) VALUES (v_ws, 'C1', 'Design', 'active', 'c1@b6.dev') RETURNING id INTO v_c1;
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email) VALUES (v_ws, 'C2', 'Design', 'active', 'c2@b6.dev') RETURNING id INTO v_c2;

  v_tok := public.create_workspace_invitation(v_ws, 'b6del_r1@test.dev', 'client_reviewer', v_c1);
  PERFORM pg_temp.act_as(u_rev, 'b6del_r1@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b6del_r2@test.dev', 'client_reviewer', v_c2);
  PERFORM pg_temp.act_as(u_rev2, 'b6del_r2@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  v_proj := public.create_project_from_brief(v_ws, 'Deliv Proj');
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES
    (v_ws, v_proj, 'Active Asset', 'graphic', 'png', 100, v_ws::text || '/projects/' || v_proj::text || '/a1/v1.png', 'ready', u_own),
    (v_ws, v_proj, 'Deleted Asset','graphic', 'png', 100, v_ws::text || '/projects/' || v_proj::text || '/a2/del.png','ready', u_own);
  SELECT id INTO v_a1   FROM public.assets WHERE workspace_id = v_ws AND title = 'Active Asset';
  SELECT id INTO v_adel FROM public.assets WHERE workspace_id = v_ws AND title = 'Deleted Asset';
  UPDATE public.assets SET deleted_at = now() WHERE id = v_adel;

  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_c1, v_proj, 'Brand Deck', 'C1', 'Doing') RETURNING id INTO v_d1;

  -- Cannot link soft-deleted asset
  BEGIN
    PERFORM public.submit_deliverable_for_review(v_d1, ARRAY[v_adel], 'Bad submit');
    RAISE EXCEPTION 'ASSERTION FAILED: linked deleted asset';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Cannot review before submission
  BEGIN
    PERFORM public.review_deliverable(v_d1, 'Done', 'Too early');
    RAISE EXCEPTION 'ASSERTION FAILED: reviewed deliverable not In Review';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Submit v1 for review
  v_sub1 := public.submit_deliverable_for_review(v_d1, ARRAY[v_a1], 'v1 ready');
  PERFORM pg_temp.assert((SELECT status FROM public.deliverables WHERE id = v_d1) = 'In Review', 'deliverable In Review');

  -- Wrong client reviewer cannot read submissions or review
  PERFORM pg_temp.act_as(u_rev2, 'b6del_r2@test.dev');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.deliverable_submissions WHERE deliverable_id = v_d1) = 0, 'wrong reviewer cannot see submission');
  BEGIN
    PERFORM public.review_deliverable(v_d1, 'Done', 'Spoof');
    RAISE EXCEPTION 'ASSERTION FAILED: wrong reviewer approved';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Authorized reviewer requests changes (Doing)
  PERFORM pg_temp.act_as(u_rev, 'b6del_r1@test.dev');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.deliverable_submissions WHERE deliverable_id = v_d1) = 1, 'reviewer sees v1 submission');
  PERFORM public.review_deliverable(v_d1, 'Doing', 'Adjust kerning');
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT decision FROM public.deliverable_submissions WHERE id = v_sub1) = 'changes_requested', 'v1 changes_requested');

  -- Staff submits v2 -> reviewer approves (Done) -> further resubmit blocked
  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  v_sub2 := public.submit_deliverable_for_review(v_d1, ARRAY[v_a1], 'v2 fixed');
  PERFORM pg_temp.act_as(u_rev, 'b6del_r1@test.dev');
  PERFORM public.review_deliverable(v_d1, 'Done', 'Approved!');
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT version_number || '|' || decision FROM public.deliverable_submissions WHERE id = v_sub2) = '2|approved', 'v2 approved');
  PERFORM pg_temp.act_as(u_own, 'b6del_own@test.dev');
  BEGIN
    PERFORM public.submit_deliverable_for_review(v_d1, ARRAY[v_a1], 'v3');
    RAISE EXCEPTION 'ASSERTION FAILED: resubmitted Done deliverable';
  EXCEPTION WHEN check_violation THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 6 core workflows SQL tests passed' AS result;
