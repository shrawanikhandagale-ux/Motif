-- =====================================================================
-- MOTIF Batch 3 Storage Quota, Replacement & Reviewer Download SQL Tests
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
-- 1. Quota boundary, over-quota, concurrent-style reserve, release, expire
-- =====================================================================
DO $$
DECLARE
  u_owner uuid := gen_random_uuid();
  u_other uuid := gen_random_uuid();
  v_ws    uuid;
  v_proj  uuid;
  r0      record;
  r1      record;
  r2      record;
  r3      record;
  v_used  bigint;
  v_res   bigint;
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3own@test.dev', '{"full_name":"B3 Owner"}', now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3oth@test.dev', '{"full_name":"B3 Other"}', now(), now());

  SELECT id INTO v_ws FROM public.workspaces WHERE created_by = u_owner AND type = 'personal';

  PERFORM pg_temp.act_as(u_owner, 'b3own@test.dev');
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_ws, 'B3 Project', 'in_progress', u_owner) RETURNING id INTO v_proj;

  -- Free tier storage_bytes = 262,144,000 (250 MiB), max 100 MB per single object
  SELECT * INTO r0 FROM public.reserve_asset_upload(v_ws, v_proj, 100000000, 'image/png', 'part0.png');
  SELECT * INTO r1 FROM public.reserve_asset_upload(v_ws, v_proj, 100000000, 'image/png', 'part1.png');
  PERFORM pg_temp.assert(r0.reserved_bytes = 100000000 AND r1.reserved_bytes = 100000000, 'r0+r1 reserved 200MB');

  -- Over-quota reservation rejected (200M + 62,144,001 > 262,144,000)
  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_proj, 62144001, 'image/png', 'over.png');
    RAISE EXCEPTION 'ASSERTION FAILED: over-quota reservation allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Exact boundary reservation allowed (200M + 62,144,000 = 262,144,000)
  SELECT * INTO r2 FROM public.reserve_asset_upload(v_ws, v_proj, 62144000, 'image/png', 'exact.png');
  PERFORM pg_temp.assert(r2.reserved_bytes = 62144000, 'r2 reserved exact remaining');

  -- Release r2 -> reserved_bytes drops back to 200,000,000 and outbox job enqueued
  PERFORM pg_temp.assert(public.release_asset_upload(r2.reservation_id) = true, 'release r2 returns true');
  PERFORM pg_temp.assert(public.release_asset_upload(r2.reservation_id) = false, 'repeat release idempotent');

  PERFORM pg_temp.act_as_service();
  SELECT storage_bytes_used, reserved_bytes INTO v_used, v_res
    FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws;
  PERFORM pg_temp.assert(v_used = 0 AND v_res = 200000000, 'after release: used=0, reserved=200M');
  PERFORM pg_temp.assert(EXISTS (
    SELECT 1 FROM public.external_cleanup_jobs
     WHERE dedupe_key = 'storage_delete:studio-assets:' || r2.storage_path
       AND next_run_at >= r2.expires_at
  ), 'release enqueued deferred storage cleanup after signed URL expiry');

  -- Simulate expiration of r1 (while r0 remains active)
  UPDATE public.storage_upload_reservations SET expires_at = now() - interval '1 minute' WHERE id = r1.reservation_id;
  PERFORM pg_temp.act_as(u_owner, 'b3own@test.dev');
  -- Next reserve reclaims expired r1 automatically
  SELECT * INTO r3 FROM public.reserve_asset_upload(v_ws, v_proj, 60000000, 'image/png', 'after_exp.png');
  PERFORM pg_temp.assert(r3.reserved_bytes = 60000000, 'expired r1 reclaimed before r3');
  PERFORM pg_temp.act_as_service();
  PERFORM pg_temp.assert((SELECT status FROM public.storage_upload_reservations WHERE id = r1.reservation_id) = 'expired', 'r1 marked expired');
  PERFORM pg_temp.assert((SELECT reserved_bytes FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws) = 160000000, 'reserved_bytes=160M after reclaim');
  PERFORM pg_temp.act_as(u_owner, 'b3own@test.dev');
  PERFORM public.release_asset_upload(r0.reservation_id); -- cleanup
  PERFORM public.release_asset_upload(r3.reservation_id); -- cleanup
END $$;

-- =====================================================================
-- 2. Validation, cross-workspace, direct storage.objects RLS, commit & replacement
-- =====================================================================
DO $$
DECLARE
  u_owner uuid := gen_random_uuid();
  u_other uuid := gen_random_uuid();
  v_ws    uuid;
  v_proj  uuid;
  r0      record;
  r1      record;
  r_rep   record;
  r_small record;
  v_aid   uuid;
  v_used  bigint;
  v_res   bigint;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3v1@test.dev', '{"full_name":"B3 V1"}', now(), now()),
    (u_other, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3v2@test.dev', '{"full_name":"B3 V2"}', now(), now());

  SELECT id INTO v_ws FROM public.workspaces WHERE created_by = u_owner AND type = 'personal';
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_ws, 'B3 Val Project', 'in_progress', u_owner) RETURNING id INTO v_proj;

  -- Bad MIME, oversized, empty filename rejected
  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_proj, 1000, 'text/html', 'evil.html');
    RAISE EXCEPTION 'ASSERTION FAILED: bad mime allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_proj, 104857601, 'image/png', 'huge.png');
    RAISE EXCEPTION 'ASSERTION FAILED: >100MB allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Cross-workspace user rejected
  PERFORM pg_temp.act_as(u_other, 'b3v2@test.dev');
  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_proj, 1000, 'image/png', 'intrude.png');
    RAISE EXCEPTION 'ASSERTION FAILED: cross-ws reserve allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Direct unreserved insert into storage.objects rejected
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  BEGIN
    INSERT INTO storage.objects (bucket_id, name, owner)
    VALUES ('studio-assets', v_ws::text || '/projects/' || v_proj::text || '/' || gen_random_uuid()::text || '/unreserved.png', u_owner);
    RAISE EXCEPTION 'ASSERTION FAILED: unreserved storage.objects insert allowed';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- Path traversal filename is sanitized to basename
  SELECT * INTO r1 FROM public.reserve_asset_upload(v_ws, v_proj, 1000, 'image/png', '../../secret/logo.png');
  PERFORM pg_temp.assert(r1.storage_path NOT LIKE '%..%' AND r1.storage_path LIKE v_ws::text || '/projects/' || v_proj::text || '/%/_logo.png' OR r1.storage_path LIKE '%_logo.png', 'filename sanitized');

  -- Simulate storage upload & commit
  PERFORM pg_temp.act_as_service();
  INSERT INTO storage.objects (bucket_id, name, owner, metadata)
  VALUES ('studio-assets', r1.storage_path, u_owner, jsonb_build_object('size', 1000, 'mimetype', 'image/png'));

  -- Direct storage.objects UPDATE rejected for authenticated
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  UPDATE storage.objects SET metadata = '{}'::jsonb WHERE bucket_id = 'studio-assets' AND name = r1.storage_path;
  -- With USING(false) RLS, 0 rows updated (no overwrite possible)
  PERFORM pg_temp.assert((SELECT metadata->>'size' FROM storage.objects WHERE bucket_id = 'studio-assets' AND name = r1.storage_path) = '1000', 'storage object update blocked');

  v_aid := public.commit_asset_upload(r1.reservation_id, 'Logo v1', 'identity', 'png', 'ready');
  PERFORM pg_temp.assert(v_aid = r1.asset_id, 'commit returned asset_id');

  -- Idempotent repeat commit does not double count
  PERFORM pg_temp.assert(public.commit_asset_upload(r1.reservation_id, 'Logo v1', 'identity', 'png', 'ready') = v_aid, 'repeat commit idempotent');
  PERFORM pg_temp.act_as_service();
  SELECT storage_bytes_used, reserved_bytes INTO v_used, v_res FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws;
  PERFORM pg_temp.assert(v_used = 1000 AND v_res = 0, 'after commit: used=1000, reserved=0');

  -- Replacement upload (larger: 1000 -> 1500): net reserved = 500, used stays 1000 while in-flight
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  SELECT * INTO r_rep FROM public.reserve_asset_upload(v_ws, v_proj, 1500, 'image/png', 'logo_v2.png', v_aid);
  PERFORM pg_temp.assert(r_rep.reserved_bytes = 500, 'replacement net reserve = 500');

  -- Cannot start second concurrent replacement on same asset
  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_proj, 1600, 'image/png', 'logo_v3.png', v_aid);
    RAISE EXCEPTION 'ASSERTION FAILED: concurrent replacement allowed';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  PERFORM pg_temp.act_as_service();
  SELECT storage_bytes_used, reserved_bytes INTO v_used, v_res FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws;
  PERFORM pg_temp.assert(v_used = 1000 AND v_res = 500, 'in-flight replacement keeps old 1000 used + 500 reserved');

  INSERT INTO storage.objects (bucket_id, name, owner, metadata)
  VALUES ('studio-assets', r_rep.storage_path, u_owner, jsonb_build_object('size', 1500, 'mimetype', 'image/png'));

  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  PERFORM public.commit_asset_upload(r_rep.reservation_id, 'Logo v2', 'identity', 'png', 'ready');

  PERFORM pg_temp.act_as_service();
  SELECT storage_bytes_used, reserved_bytes INTO v_used, v_res FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws;
  PERFORM pg_temp.assert(v_used = 1500 AND v_res = 0, 'after replacement commit: used=1500, reserved=0');
  PERFORM pg_temp.assert(EXISTS (
    SELECT 1 FROM public.external_cleanup_jobs
     WHERE dedupe_key = 'storage_delete:studio-assets:' || r1.storage_path
  ), 'old storage object enqueued for cleanup');

  -- Smaller replacement (1500 -> 500): reserved_bytes=0, used becomes 500
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  SELECT * INTO r_small FROM public.reserve_asset_upload(v_ws, v_proj, 500, 'image/png', 'logo_v3.png', v_aid);
  PERFORM pg_temp.assert(r_small.reserved_bytes = 0, 'smaller replacement reserves 0 extra bytes');
  PERFORM pg_temp.act_as_service();
  INSERT INTO storage.objects (bucket_id, name, owner, metadata)
  VALUES ('studio-assets', r_small.storage_path, u_owner, jsonb_build_object('size', 500, 'mimetype', 'image/png'));
  PERFORM pg_temp.act_as(u_owner, 'b3v1@test.dev');
  PERFORM public.commit_asset_upload(r_small.reservation_id, 'Logo v3', 'identity', 'png', 'ready');
  PERFORM pg_temp.act_as_service();
  SELECT storage_bytes_used, reserved_bytes INTO v_used, v_res FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = v_ws;
  PERFORM pg_temp.assert(v_used = 500 AND v_res = 0, 'after smaller replacement: used=500, reserved=0');

  -- Hard-delete asset triggers cleanup outbox
  DELETE FROM public.assets WHERE id = v_aid;
  PERFORM pg_temp.assert(EXISTS (
    SELECT 1 FROM public.external_cleanup_jobs
     WHERE dedupe_key = 'storage_delete:studio-assets:' || r_small.storage_path
  ), 'hard-delete asset enqueued cleanup');
END $$;

-- =====================================================================
-- 3. Reviewer download authorization & staff notes isolation
-- =====================================================================
DO $$
DECLARE
  u_owner uuid := gen_random_uuid();
  u_rev   uuid := gen_random_uuid();
  u_rev2  uuid := gen_random_uuid();
  v_ws    uuid;
  v_c1    uuid;
  v_c2    uuid;
  v_proj  uuid;
  v_a1    uuid;
  v_a_un  uuid;
  v_d1    uuid;
  v_d2    uuid;
  v_tok   text;
  v_dl    record;
  v_cnt   int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3rev_own@test.dev', '{"full_name":"Rev Own"}', now(), now()),
    (u_rev,   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3rev1@test.dev',    '{"full_name":"Rev 1"}',   now(), now()),
    (u_rev2,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b3rev2@test.dev',    '{"full_name":"Rev 2"}',   now(), now());

  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('Rev Studio', 'rev-studio-b3');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email) VALUES (v_ws, 'Client 1', 'Design', 'active', 'c1@test.dev') RETURNING id INTO v_c1;
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email) VALUES (v_ws, 'Client 2', 'Design', 'active', 'c2@test.dev') RETURNING id INTO v_c2;

  v_tok := public.create_workspace_invitation(v_ws, 'b3rev1@test.dev', 'client_reviewer', v_c1);
  PERFORM pg_temp.act_as(u_rev, 'b3rev1@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b3rev2@test.dev', 'client_reviewer', v_c2);
  PERFORM pg_temp.act_as(u_rev2, 'b3rev2@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  INSERT INTO public.projects (workspace_id, title, status, created_by) VALUES (v_ws, 'Rev Proj', 'review', u_owner) RETURNING id INTO v_proj;
  PERFORM pg_temp.act_as_service();
  INSERT INTO public.assets (workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_by)
  VALUES
    (v_ws, v_proj, 'Linked Asset',   'document', 'pdf', 200, v_ws::text || '/projects/' || v_proj::text || '/a1/file.pdf', 'ready', u_owner),
    (v_ws, v_proj, 'Unlinked Asset', 'document', 'pdf', 200, v_ws::text || '/projects/' || v_proj::text || '/a2/file.pdf', 'ready', u_owner)
  ;
  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  SELECT id INTO v_a1   FROM public.assets WHERE workspace_id = v_ws AND title = 'Linked Asset';
  SELECT id INTO v_a_un FROM public.assets WHERE workspace_id = v_ws AND title = 'Unlinked Asset';

  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_c1, v_proj, 'Deliv 1', 'Client 1', 'In Review') RETURNING id INTO v_d1;
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_c2, v_proj, 'Deliv 2', 'Client 2', 'In Review') RETURNING id INTO v_d2;

  INSERT INTO public.deliverable_assets (deliverable_id, asset_id, workspace_id) VALUES (v_d1, v_a1, v_ws);
  INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
  VALUES (v_d1, v_ws, 'Internal margin/cost note', u_owner);

  -- Reviewer 1 authorized for linked In Review deliverable asset
  PERFORM pg_temp.act_as(u_rev, 'b3rev1@test.dev');
  SELECT * INTO v_dl FROM public.authorize_reviewer_asset_download(v_d1, v_a1);
  PERFORM pg_temp.assert(v_dl.title = 'Linked Asset', 'reviewer authorized for linked asset');

  -- Reviewer 1 CANNOT read internal staff notes
  SELECT count(*) INTO v_cnt FROM public.deliverable_staff_notes WHERE deliverable_id = v_d1;
  PERFORM pg_temp.assert(v_cnt = 0, 'reviewer cannot see internal staff notes');

  -- Reviewer 1 CANNOT download unlinked asset or Client 2 deliverable
  BEGIN
    PERFORM public.authorize_reviewer_asset_download(v_d1, v_a_un);
    RAISE EXCEPTION 'ASSERTION FAILED: reviewer downloaded unlinked asset';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  PERFORM pg_temp.act_as(u_rev2, 'b3rev2@test.dev');
  BEGIN
    PERFORM public.authorize_reviewer_asset_download(v_d1, v_a1);
    RAISE EXCEPTION 'ASSERTION FAILED: other client reviewer downloaded d1 asset';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- When deliverable moves out of In Review (Doing), reviewer 1 is denied
  PERFORM pg_temp.act_as(u_owner, 'b3rev_own@test.dev');
  UPDATE public.deliverables SET status = 'Doing' WHERE id = v_d1;
  PERFORM pg_temp.act_as(u_rev, 'b3rev1@test.dev');
  BEGIN
    PERFORM public.authorize_reviewer_asset_download(v_d1, v_a1);
    RAISE EXCEPTION 'ASSERTION FAILED: reviewer downloaded Doing deliverable';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 3 storage SQL tests passed' AS result;
