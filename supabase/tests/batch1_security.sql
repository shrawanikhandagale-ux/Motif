-- =====================================================================
-- MOTIF Batch 1 Security Tests (SEC-02, AUTH-01, SEC-05)
-- Runs in one rolled-back transaction against local Postgres 17.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.act_as(uid uuid, em text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'email', em, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.act_as_anon() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  PERFORM set_config('role', 'anon', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.act_as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', '', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.assert(cond boolean, msg text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT coalesce(cond, false) THEN RAISE EXCEPTION 'ASSERTION FAILED: %', msg; END IF; END $$;

-- =====================================================================
-- 1. AUTH-01: Signup name length & edge-case tests
-- =====================================================================
DO $$
DECLARE
  u_norm  uuid := gen_random_uuid();
  u_long  uuid := gen_random_uuid();
  u_max   uuid := gen_random_uuid();
  u_empty uuid := gen_random_uuid();
  u_null  uuid := gen_random_uuid();
  u_uni   uuid := gen_random_uuid();
  v_long_name text := repeat('A', 100);
  v_max_name  text := repeat('M', 250);
  v_uni_name  text := 'Sébastien 🎨 — Atelier Noël & Co. ' || repeat('é', 50);
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_norm,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'norm@test.dev',  jsonb_build_object('full_name', 'Normal Creator'), now(), now()),
    (u_long,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'long@test.dev',  jsonb_build_object('full_name', v_long_name), now(), now()),
    (u_max,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'max@test.dev',   jsonb_build_object('full_name', v_max_name), now(), now()),
    (u_empty, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'empty@test.dev', jsonb_build_object('full_name', '   '), now(), now()),
    (u_null,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'null@test.dev',  '{}'::jsonb, now(), now()),
    (u_uni,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'uni@test.dev',   jsonb_build_object('full_name', v_uni_name), now(), now());

  -- Verify profile full_name preserved & personal workspace + owner membership created
  PERFORM pg_temp.assert((SELECT full_name FROM public.profiles WHERE id = u_long) = v_long_name, 'long full_name preserved');
  PERFORM pg_temp.assert((SELECT full_name FROM public.profiles WHERE id = u_max)  = v_max_name,  'max full_name preserved');
  PERFORM pg_temp.assert((SELECT full_name FROM public.profiles WHERE id = u_uni)  = v_uni_name,  'unicode full_name preserved');
  PERFORM pg_temp.assert((SELECT char_length(name) <= 80 FROM public.workspaces WHERE created_by = u_max AND type = 'personal'), 'max ws name <= 80');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspaces WHERE type = 'personal' AND created_by IN (u_norm, u_long, u_max, u_empty, u_null, u_uni)) = 6, 'all 6 personal workspaces created');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_members m JOIN public.workspaces w ON w.id = m.workspace_id WHERE w.type = 'personal' AND m.role = 'owner' AND m.user_id IN (u_norm, u_long, u_max, u_empty, u_null, u_uni)) = 6, 'all 6 owner memberships created');
END $$;

-- =====================================================================
-- 2. SEC-02: Collaborator project update & proven_skills tests
-- =====================================================================
DO $$
DECLARE
  u_owner  uuid := gen_random_uuid();
  u_admin  uuid := gen_random_uuid();
  u_member uuid := gen_random_uuid();
  u_collab uuid := gen_random_uuid();
  v_ws     uuid;
  v_proj   uuid;
  v_unassigned uuid;
  v_tok    text;
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'owner@sec02.dev',  '{"full_name":"Owner"}', now(), now()),
    (u_admin,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'admin@sec02.dev',  '{"full_name":"Admin"}', now(), now()),
    (u_member, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'member@sec02.dev', '{"full_name":"Member"}', now(), now()),
    (u_collab, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'collab@sec02.dev', '{"full_name":"Collab"}', now(), now());

  -- Owner creates studio, upgrades to studio_starter so admin + member seats fit
  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('Sec02 Studio', 'sec02-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  -- Add admin, member, collaborator via invitation flow
  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'admin@sec02.dev', 'admin');
  PERFORM pg_temp.act_as(u_admin, 'admin@sec02.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'member@sec02.dev', 'member');
  PERFORM pg_temp.act_as(u_member, 'member@sec02.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'collab@sec02.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_collab, 'collab@sec02.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Owner creates brief-backed project & unassigned project; assigns collab to first only
  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  INSERT INTO public.projects (workspace_id, brief_id, title, status, created_by)
  VALUES (v_ws, 'brief-cafe', 'Assigned Brief Project', 'in_progress', u_owner) RETURNING id INTO v_proj;
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_ws, 'Unassigned Project', 'in_progress', u_owner) RETURNING id INTO v_unassigned;
  INSERT INTO public.project_assignees (workspace_id, project_id, user_id) VALUES (v_ws, v_proj, u_collab);

  -- Test 1: Collaborator attempting to mark project completed -> MUST FAIL & proven_skills = 0
  PERFORM pg_temp.act_as(u_collab, 'collab@sec02.dev');
  BEGIN
    UPDATE public.projects SET status = 'completed' WHERE id = v_proj;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator marked project completed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT count(*) FROM public.proven_skills WHERE project_id = v_proj) = 0, 'proven_skills unchanged after rejected completion');

  -- Test 2: Collaborator attempting to change protected fields (client_name, is_portfolio_item, brief_id) -> MUST FAIL
  PERFORM pg_temp.act_as(u_collab, 'collab@sec02.dev');
  BEGIN
    UPDATE public.projects SET client_name = 'Hijacked Client' WHERE id = v_proj;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator changed client_name';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    UPDATE public.projects SET is_portfolio_item = true WHERE id = v_proj;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator changed is_portfolio_item';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Test 3: Collaborator performing legitimate permitted edits (title, summary, tags, status -> 'review') -> MUST SUCCEED
  UPDATE public.projects SET title = 'Updated Working Title', summary = 'Drafting.', tags = ARRAY['brand'], status = 'review' WHERE id = v_proj;
  PERFORM pg_temp.assert((SELECT status FROM public.projects WHERE id = v_proj) = 'review', 'collaborator moved project to review');

  -- Collaborator cannot update unassigned project (0 rows affected)
  UPDATE public.projects SET title = 'Sneaky' WHERE id = v_unassigned;
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT title FROM public.projects WHERE id = v_unassigned) = 'Unassigned Project', 'unassigned project untouched');

  -- Test 4: Member attempting unauthorized DELETE on project -> 0 rows deleted
  PERFORM pg_temp.act_as(u_member, 'member@sec02.dev');
  DELETE FROM public.projects WHERE id = v_proj;
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT count(*) FROM public.projects WHERE id = v_proj) = 1, 'member cannot delete project');

  -- Test 5: Admin performing permitted update (status -> 'completed') -> MUST SUCCEED & award proven_skills
  PERFORM pg_temp.act_as(u_admin, 'admin@sec02.dev');
  UPDATE public.projects SET status = 'completed' WHERE id = v_proj;
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT count(*) FROM public.proven_skills WHERE project_id = v_proj) > 0, 'legitimate completion awarded proven_skills');

  -- Test 6: Collaborator cannot reopen completed project
  PERFORM pg_temp.act_as(u_collab, 'collab@sec02.dev');
  BEGIN
    UPDATE public.projects SET status = 'in_progress' WHERE id = v_proj;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator reopened completed project';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Test 7: Owner performing permitted update on unassigned project -> MUST SUCCEED
  PERFORM pg_temp.act_as(u_owner, 'owner@sec02.dev');
  UPDATE public.projects SET client_name = 'Ember & Oak' WHERE id = v_unassigned;
  PERFORM pg_temp.assert((SELECT client_name FROM public.projects WHERE id = v_unassigned) = 'Ember & Oak', 'owner updated project');
END $$;

-- =====================================================================
-- 3. SEC-05: Marketplace inquiry DB protection & rate/token guard tests
-- =====================================================================
DO $$
DECLARE
  u_seller uuid := gen_random_uuid();
  u_buyer  uuid := gen_random_uuid();
  v_ws     uuid;
  v_list   uuid;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_seller, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'seller@sec05.dev', '{"full_name":"Seller"}', now(), now()),
    (u_buyer,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'buyer@sec05.dev',  '{"full_name":"Buyer"}', now(), now());

  PERFORM pg_temp.act_as(u_seller, 'seller@sec05.dev');
  SELECT id INTO v_ws FROM public.workspaces WHERE created_by = u_seller AND type = 'personal';
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, price_cents, is_published)
  VALUES (v_ws, u_seller, 'Type Specimen', 'type-spec-sec05', 'Tag', 'Desc', 'type', 1500, true) RETURNING id INTO v_list;

  -- Anon direct INSERT MUST BE REJECTED
  PERFORM pg_temp.act_as_anon();
  BEGIN
    INSERT INTO public.marketplace_inquiries (listing_id, buyer_email, subject, message)
    VALUES (v_list, 'anon@evil.dev', 'Hi', 'Direct insert attempt');
    RAISE EXCEPTION 'ASSERTION FAILED: anon direct insert into marketplace_inquiries succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Anon calling guard RPC directly MUST BE REJECTED
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('tok1', v_list, 'anon@evil.dev');
    RAISE EXCEPTION 'ASSERTION FAILED: anon called check_and_record_inquiry_guard';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Authenticated buyer direct INSERT MUST BE REJECTED (routed through submit-inquiry per Migration 14)
  PERFORM pg_temp.act_as(u_buyer, 'buyer@sec05.dev');
  BEGIN
    INSERT INTO public.marketplace_inquiries (listing_id, buyer_email, subject, message)
    VALUES (v_list, 'buyer@sec05.dev', 'Question', 'Does it include WOFF2?');
    RAISE EXCEPTION 'ASSERTION FAILED: authenticated direct insert into marketplace_inquiries succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Service role inquiry guard: fresh token passes, reused token fails, >5 per email fails
  PERFORM pg_temp.act_as_service();
  PERFORM public.check_and_record_inquiry_guard('hash_a', v_list, 'rate@test.dev');
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('hash_a', v_list, 'rate@test.dev');
    RAISE EXCEPTION 'ASSERTION FAILED: reused Turnstile token allowed';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  PERFORM public.check_and_record_inquiry_guard('hash_b', v_list, 'rate@test.dev');
  PERFORM public.check_and_record_inquiry_guard('hash_c', v_list, 'rate@test.dev');
  PERFORM public.check_and_record_inquiry_guard('hash_d', v_list, 'rate@test.dev');
  PERFORM public.check_and_record_inquiry_guard('hash_e', v_list, 'rate@test.dev');
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('hash_f', v_list, 'rate@test.dev');
    RAISE EXCEPTION 'ASSERTION FAILED: email rate limit (>5) was not enforced';
  EXCEPTION WHEN too_many_connections THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 1 security SQL tests passed' AS result;
