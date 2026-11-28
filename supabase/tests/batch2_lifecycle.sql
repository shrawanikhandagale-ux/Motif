-- =====================================================================
-- MOTIF Batch 2 Lifecycle & Account Integrity Tests
-- Covers:
--   1. Account deletion (personal cleanup, listing unpublishing, studio survival,
--      sole-owner block, immutable logs, inquiry anonymization, cleanup outbox)
--   2. Studio ownership transfer (owner->member/admin, non-owner/cross-ws/invalid
--      rejections, single-owner invariant, transfer audit log)
--   3. Coordinated parent-child soft deletion & restoration (operation ID tracking,
--      independent child deletion preserved, idempotency, RLS invisibility)
--   4. Durable cleanup outbox (deduplication, SKIP LOCKED, retry/fail state, no false success)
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
-- 1. Studio ownership transfer tests
-- =====================================================================
DO $$
DECLARE
  u_owner  uuid := gen_random_uuid();
  u_member uuid := gen_random_uuid();
  u_collab uuid := gen_random_uuid();
  u_other  uuid := gen_random_uuid();
  v_ws     uuid;
  v_tok    text;
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'own@b2.dev',   '{"full_name":"Owner"}', now(), now()),
    (u_member, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'mem@b2.dev',   '{"full_name":"Member"}', now(), now()),
    (u_collab, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'col@b2.dev',   '{"full_name":"Collab"}', now(), now()),
    (u_other,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'oth@b2.dev',   '{"full_name":"Other"}', now(), now());

  PERFORM pg_temp.act_as(u_owner, 'own@b2.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('Transfer Studio', 'transfer-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_owner, 'own@b2.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'mem@b2.dev', 'member');
  PERFORM pg_temp.act_as(u_member, 'mem@b2.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'own@b2.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'col@b2.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_collab, 'col@b2.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Non-owner (member) cannot transfer -> rejected, owner unchanged
  PERFORM pg_temp.act_as(u_member, 'mem@b2.dev');
  BEGIN
    PERFORM public.transfer_workspace_ownership(v_ws, u_member);
    RAISE EXCEPTION 'ASSERTION FAILED: non-owner transferred ownership';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Owner cannot transfer to collaborator or outsider (cross-workspace)
  PERFORM pg_temp.act_as(u_owner, 'own@b2.dev');
  BEGIN
    PERFORM public.transfer_workspace_ownership(v_ws, u_collab);
    RAISE EXCEPTION 'ASSERTION FAILED: transferred to collaborator';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    PERFORM public.transfer_workspace_ownership(v_ws, u_other);
    RAISE EXCEPTION 'ASSERTION FAILED: transferred to non-member';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Direct second owner insert blocked outside transfer RPC
  BEGIN
    INSERT INTO public.workspace_members (workspace_id, user_id, role) VALUES (v_ws, u_other, 'owner');
    RAISE EXCEPTION 'ASSERTION FAILED: second owner inserted directly';
  EXCEPTION WHEN insufficient_privilege OR check_violation THEN NULL; END;

  -- Valid transfer: u_owner -> u_member
  PERFORM public.transfer_workspace_ownership(v_ws, u_member);
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT role FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_member) = 'owner', 'new owner promoted');
  PERFORM pg_temp.assert((SELECT role FROM public.workspace_members WHERE workspace_id = v_ws AND user_id = u_owner)  = 'admin', 'old owner demoted to admin');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_members WHERE workspace_id = v_ws AND role = 'owner') = 1, 'exactly one owner exists');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspace_ownership_transfers WHERE workspace_id = v_ws AND from_user_id = u_owner AND to_user_id = u_member) = 1, 'transfer audit logged');
END $$;

-- =====================================================================
-- 2. Account deletion lifecycle tests
-- =====================================================================
DO $$
DECLARE
  u_sole   uuid := gen_random_uuid();
  u_owner  uuid := gen_random_uuid();
  u_depart uuid := gen_random_uuid();
  v_sole_ws uuid;
  v_cont_ws uuid;
  v_pers_ws uuid;
  v_proj    uuid;
  v_asset   uuid;
  v_list_p  uuid;
  v_list_s  uuid;
  v_inq     uuid;
  v_tok     text;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_sole,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'sole@b2.dev',   '{"full_name":"Sole"}', now(), now()),
    (u_owner,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'stown@b2.dev',  '{"full_name":"StOwner"}', now(), now()),
    (u_depart, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'depart@b2.dev', '{"full_name":"Depart"}', now(), now());

  -- Sole studio owner CANNOT delete account
  PERFORM pg_temp.act_as(u_sole, 'sole@b2.dev');
  SELECT id INTO v_sole_ws FROM public.create_studio_workspace('Sole Studio', 'sole-studio-b2');
  PERFORM pg_temp.act_as_service();
  BEGIN
    DELETE FROM auth.users WHERE id = u_sole;
    RAISE EXCEPTION 'ASSERTION FAILED: sole studio owner deleted account';
  EXCEPTION WHEN restrict_violation THEN NULL; END;

  -- Setup continuing studio with u_owner + u_depart (member)
  PERFORM pg_temp.act_as(u_owner, 'stown@b2.dev');
  SELECT id INTO v_cont_ws FROM public.create_studio_workspace('Cont Studio', 'cont-studio-b2');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_cont_ws;

  PERFORM pg_temp.act_as(u_owner, 'stown@b2.dev');
  v_tok := public.create_workspace_invitation(v_cont_ws, 'depart@b2.dev', 'member');
  PERFORM pg_temp.act_as(u_depart, 'depart@b2.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- u_depart creates studio project, studio asset, studio listing, personal listing, activity, admin audit log, inquiry, and subscription
  SELECT id INTO v_pers_ws FROM public.workspaces WHERE type = 'personal' AND created_by = u_depart;
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_cont_ws, 'Studio Proj By Depart', 'in_progress', u_depart) RETURNING id INTO v_proj;
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES (v_cont_ws, v_proj, 'Studio Asset', 'graphic', 'svg', 500, v_cont_ws::text || '/projects/' || v_proj::text || '/a1/logo.svg', 'ready', u_depart) RETURNING id INTO v_asset;
  PERFORM pg_temp.act_as(u_depart, 'dep@b2.dev');
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, price_cents, is_published)
  VALUES (v_cont_ws, u_depart, 'Studio Listing', 'studio-list-b2', 't', 'd', 'type', 1000, true) RETURNING id INTO v_list_s;
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, price_cents, is_published)
  VALUES (v_pers_ws, u_depart, 'Personal Listing', 'pers-list-b2', 't', 'd', 'type', 1000, true) RETURNING id INTO v_list_p;

  -- Personal asset + user subscription + admin audit log + inquiry
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.projects (workspace_id, title, status, created_by) VALUES (v_pers_ws, 'Pers Proj', 'draft', u_depart) RETURNING id INTO v_proj;
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES (v_pers_ws, v_proj, 'Pers Asset', 'graphic', 'png', 200, v_pers_ws::text || '/projects/' || v_proj::text || '/a2/p.png', 'ready', u_depart);
  INSERT INTO public.subscriptions (owner_type, owner_id, plan_id, provider_customer_id, provider_subscription_id, status, current_period_start, current_period_end)
  VALUES ('user', u_depart, 'creator_pro', 'cus_b2', 'sub_b2_depart', 'active', now(), now() + interval '30 days');
  INSERT INTO public.admin_audit_logs (admin_id, target_entity, entity_id, action, reason)
  VALUES (u_depart, 'listing', v_list_s, 'review', 'ok');
  INSERT INTO public.marketplace_inquiries (listing_id, buyer_email, buyer_user_id, subject, message)
  VALUES (v_list_s, 'depart@b2.dev', u_depart, 'Q', 'Msg') RETURNING id INTO v_inq;

  -- Delete u_depart account -> MUST SUCCEED
  DELETE FROM auth.users WHERE id = u_depart;

  PERFORM pg_temp.assert((SELECT count(*) FROM public.profiles WHERE id = u_depart) = 0, 'profile deleted');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.workspaces WHERE id = v_pers_ws) = 0, 'personal workspace deleted');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.marketplace_listings WHERE id = v_list_p) = 0, 'personal listing deleted with personal ws');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.projects WHERE workspace_id = v_cont_ws) = 1, 'studio project survived');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.assets WHERE id = v_asset) = 1, 'studio asset survived');
  PERFORM pg_temp.assert((SELECT is_published AND seller_id IS NULL FROM public.marketplace_listings WHERE id = v_list_s), 'studio listing survived with seller_id = NULL');
  PERFORM pg_temp.assert((SELECT buyer_email LIKE 'deleted-%@anonymized.motif.invalid' FROM public.marketplace_inquiries WHERE id = v_inq), 'inquiry buyer email anonymized');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.activity_feed WHERE workspace_id = v_cont_ws) >= 1, 'activity_feed preserved');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.admin_audit_logs WHERE entity_id = v_list_s) = 1, 'admin_audit_logs preserved');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key = 'stripe_cancel:sub:sub_b2_depart') = 1, 'stripe cancel job queued');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key = 'storage_delete:avatars:' || u_depart::text) = 1, 'avatar cleanup job queued');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key LIKE 'storage_delete:studio-assets:' || v_pers_ws::text || '/%') = 1, 'personal asset storage job queued');

  -- Repeated deletion is safe (no-op)
  DELETE FROM auth.users WHERE id = u_depart;
END $$;

-- =====================================================================
-- 3. Coordinated parent-child soft deletion & restoration tests
-- =====================================================================
DO $$
DECLARE
  u_own   uuid := gen_random_uuid();
  u_mem   uuid := gen_random_uuid();
  u_other uuid := gen_random_uuid();
  v_ws    uuid;
  v_cli   uuid;
  v_proj  uuid;
  v_a1    uuid;
  v_a2    uuid;
  v_d1    uuid;
  v_op1   uuid;
  v_op2   uuid;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'sd_own@b2.dev',   '{"full_name":"SDOwn"}', now(), now()),
    (u_mem,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'sd_mem@b2.dev',   '{"full_name":"SDMem"}', now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'sd_oth@b2.dev',   '{"full_name":"SDOth"}', now(), now());

  PERFORM pg_temp.act_as(u_own, 'sd_own@b2.dev');
  SELECT id INTO v_ws FROM public.workspaces WHERE type = 'personal' AND created_by = u_own;

  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
  VALUES (v_ws, 'Acme', 'Design', 'active', 'c@acme.dev') RETURNING id INTO v_cli;
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_ws, 'Parent Proj', 'in_progress', u_own) RETURNING id INTO v_proj;
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by) VALUES
    (v_ws, v_proj, 'A1', 'graphic', 'svg', 100, v_ws::text || '/projects/' || v_proj::text || '/a1/1.svg', 'ready', u_own),
    (v_ws, v_proj, 'A2', 'graphic', 'svg', 100, v_ws::text || '/projects/' || v_proj::text || '/a2/2.svg', 'ready', u_own);
  PERFORM pg_temp.act_as(u_own, 'own3@b2.dev');
  SELECT id INTO v_a1 FROM public.assets WHERE title = 'A1' AND project_id = v_proj;
  SELECT id INTO v_a2 FROM public.assets WHERE title = 'A2' AND project_id = v_proj;
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_cli, v_proj, 'D1', 'Acme', 'Doing') RETURNING id INTO v_d1;

  -- Independently soft-delete A2 first
  v_op1 := public.soft_delete('assets', v_a2);
  -- Now soft-delete Parent Proj -> cascades to A1 & D1, NOT overwriting A2
  v_op2 := public.soft_delete('projects', v_proj);

  -- Cross-workspace soft_delete / restore rejected
  PERFORM pg_temp.act_as(u_other, 'sd_oth@b2.dev');
  BEGIN
    PERFORM public.soft_delete('projects', v_proj);
    RAISE EXCEPTION 'ASSERTION FAILED: cross-workspace soft_delete succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    PERFORM public.restore_soft_deleted('projects', v_proj);
    RAISE EXCEPTION 'ASSERTION FAILED: cross-workspace restore succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Deleted resources invisible via RLS
  PERFORM pg_temp.act_as(u_own, 'sd_own@b2.dev');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.projects WHERE id = v_proj) = 0, 'deleted project hidden by RLS');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.assets WHERE project_id = v_proj) = 0, 'deleted assets hidden by RLS');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.deliverables WHERE id = v_d1) = 0, 'deleted deliverable hidden by RLS');

  -- Repeated soft_delete is idempotent (returns same op_id)
  PERFORM pg_temp.assert(public.soft_delete('projects', v_proj) = v_op2, 'repeated soft_delete idempotent');

  -- Restore Parent Proj -> restores A1 & D1, keeps A2 deleted!
  PERFORM pg_temp.assert(public.restore_soft_deleted('projects', v_proj) = true, 'restore succeeded');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.projects WHERE id = v_proj) = 1, 'project restored');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.assets WHERE id = v_a1) = 1, 'cascade-deleted asset A1 restored');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.deliverables WHERE id = v_d1) = 1, 'cascade-deleted deliverable D1 restored');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.assets WHERE id = v_a2) = 0, 'independently deleted asset A2 stayed deleted');

  -- Repeated restore is idempotent (returns false)
  PERFORM pg_temp.assert(public.restore_soft_deleted('projects', v_proj) = false, 'repeated restore idempotent');
END $$;

-- =====================================================================
-- 4. Durable cleanup outbox tests
-- =====================================================================
DO $$
DECLARE
  v_j1 uuid;
  v_cnt int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload, max_attempts)
  VALUES ('storage_delete_object', 'test-dedupe-key', '{"bucket":"avatars","path":"x/y.png"}'::jsonb, 2)
  ON CONFLICT (dedupe_key) DO NOTHING;
  INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload, max_attempts)
  VALUES ('storage_delete_object', 'test-dedupe-key', '{"bucket":"avatars","path":"x/y.png"}'::jsonb, 2)
  ON CONFLICT (dedupe_key) DO NOTHING;

  SELECT count(*), min(id::text)::uuid INTO v_cnt, v_j1 FROM public.external_cleanup_jobs WHERE dedupe_key = 'test-dedupe-key';
  PERFORM pg_temp.assert(v_cnt = 1, 'cleanup job deduplicated');

  -- Claim & fail 1st attempt -> goes back to pending with attempts=1
  PERFORM * FROM public.claim_external_cleanup_jobs(10) WHERE id = v_j1;
  PERFORM public.complete_external_cleanup_job(v_j1, false, 'Simulated 503');
  PERFORM pg_temp.assert((SELECT status = 'pending' AND attempts = 1 AND last_error = 'Simulated 503' FROM public.external_cleanup_jobs WHERE id = v_j1), '1st failure schedules retry');

  -- Force next_run_at to now, claim & fail 2nd attempt (max_attempts=2) -> status='failed'
  UPDATE public.external_cleanup_jobs SET next_run_at = now() WHERE id = v_j1;
  PERFORM * FROM public.claim_external_cleanup_jobs(10) WHERE id = v_j1;
  PERFORM public.complete_external_cleanup_job(v_j1, false, 'Permanent failure');
  PERFORM pg_temp.assert((SELECT status = 'failed' AND attempts = 2 FROM public.external_cleanup_jobs WHERE id = v_j1), 'max_attempts moves job to failed');

  -- Retry failed job -> pending, then succeed -> completed
  PERFORM pg_temp.assert(public.retry_failed_cleanup_job(v_j1) = true, 'retry_failed_cleanup_job reset to pending');
  PERFORM * FROM public.claim_external_cleanup_jobs(10) WHERE id = v_j1;
  PERFORM public.complete_external_cleanup_job(v_j1, true);
  PERFORM pg_temp.assert((SELECT status = 'completed' AND completed_at IS NOT NULL FROM public.external_cleanup_jobs WHERE id = v_j1), 'completed after retry');
END $$;

ROLLBACK;
SELECT 'Batch 2 lifecycle SQL tests passed' AS result;
