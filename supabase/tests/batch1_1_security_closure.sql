-- =====================================================================
-- MOTIF Batch 1.1 Security Closure Tests
-- Covers:
--   1. Both anon AND authenticated cannot directly INSERT into marketplace_inquiries
--   2. Unpublished/nonexistent listing does NOT consume Turnstile token or rate-limit budget
--   3. Per-listing 20/hour cap
--   4. Authenticated user_id rate limit prevents buyer_email rotation bypass
--   5. Legitimate member project UPDATE still works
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

DO $$
DECLARE
  u_owner  uuid := gen_random_uuid();
  u_member uuid := gen_random_uuid();
  u_buyer  uuid := gen_random_uuid();
  v_ws     uuid;
  v_proj   uuid;
  v_tok    text;
  v_pub    uuid;
  v_unpub  uuid;
  i        int;
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_owner,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'owner@b11.dev',  '{"full_name":"Owner"}', now(), now()),
    (u_member, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'member@b11.dev', '{"full_name":"Member"}', now(), now()),
    (u_buyer,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'buyer@b11.dev',  '{"full_name":"Buyer"}', now(), now());

  -- 1. Legitimate member project UPDATE still works
  PERFORM pg_temp.act_as(u_owner, 'owner@b11.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B11 Studio', 'b11-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_owner, 'owner@b11.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'member@b11.dev', 'member');
  PERFORM pg_temp.act_as(u_member, 'member@b11.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_owner, 'owner@b11.dev');
  INSERT INTO public.projects (workspace_id, brief_id, title, status, created_by)
  VALUES (v_ws, 'brief-cafe', 'Member Project', 'in_progress', u_owner) RETURNING id INTO v_proj;

  PERFORM pg_temp.act_as(u_member, 'member@b11.dev');
  UPDATE public.projects SET title = 'Member Updated', status = 'completed' WHERE id = v_proj;
  PERFORM pg_temp.assert((SELECT status FROM public.projects WHERE id = v_proj) = 'completed', 'member can update & complete project');

  -- 2. Published vs unpublished listings
  PERFORM pg_temp.act_as(u_owner, 'owner@b11.dev');
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, price_cents, is_published)
  VALUES (v_ws, u_owner, 'Pub Item', 'pub-b11', 'Tag', 'Desc', 'type', 1000, true) RETURNING id INTO v_pub;
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, price_cents, is_published)
  VALUES (v_ws, u_owner, 'Unpub Item', 'unpub-b11', 'Tag', 'Desc', 'type', 1000, false) RETURNING id INTO v_unpub;

  -- 3. Neither anon NOR authenticated can directly INSERT into marketplace_inquiries
  PERFORM pg_temp.act_as_anon();
  BEGIN
    INSERT INTO public.marketplace_inquiries (listing_id, buyer_email, subject, message)
    VALUES (v_pub, 'anon@b11.dev', 'Hi', 'Direct anon');
    RAISE EXCEPTION 'ASSERTION FAILED: anon direct insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  PERFORM pg_temp.act_as(u_buyer, 'buyer@b11.dev');
  BEGIN
    INSERT INTO public.marketplace_inquiries (listing_id, buyer_email, subject, message)
    VALUES (v_pub, 'buyer@b11.dev', 'Hi', 'Direct auth');
    RAISE EXCEPTION 'ASSERTION FAILED: authenticated direct insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;

  -- 4. Unpublished & nonexistent listings fail with no_data_found WITHOUT consuming token or rate-limit budget
  PERFORM pg_temp.act_as_service();
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('tok_unpub', v_unpub, 'victim@b11.dev', NULL);
    RAISE EXCEPTION 'ASSERTION FAILED: unpublished listing accepted';
  EXCEPTION WHEN no_data_found THEN NULL; END;
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('tok_missing', gen_random_uuid(), 'victim@b11.dev', NULL);
    RAISE EXCEPTION 'ASSERTION FAILED: missing listing accepted';
  EXCEPTION WHEN no_data_found THEN NULL; END;
  PERFORM pg_temp.assert((SELECT count(*) FROM private.turnstile_used_tokens WHERE token_hash IN ('tok_unpub','tok_missing')) = 0, 'invalid listing did not consume token');
  PERFORM pg_temp.assert((SELECT count(*) FROM private.inquiry_rate_limits WHERE bucket_key = 'email:victim@b11.dev') = 0, 'invalid listing did not consume email quota');

  -- 5. Authenticated user_id rate limit blocks rotating buyer_email (>5)
  FOR i IN 1..5 LOOP
    PERFORM public.check_and_record_inquiry_guard('tok_u_' || i, v_pub, 'rot' || i || '@b11.dev', u_buyer);
  END LOOP;
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('tok_u_6', v_pub, 'rot6@b11.dev', u_buyer);
    RAISE EXCEPTION 'ASSERTION FAILED: user_id rate limit did not block email rotation';
  EXCEPTION WHEN too_many_connections THEN NULL; END;

  -- 6. Per-listing 20/hour cap (5 already recorded above; 6..20 pass, 21st fails)
  FOR i IN 6..20 LOOP
    PERFORM public.check_and_record_inquiry_guard('tok_l_' || i, v_pub, 'uniq' || i || '@b11.dev', NULL);
  END LOOP;
  BEGIN
    PERFORM public.check_and_record_inquiry_guard('tok_l_21', v_pub, 'uniq21@b11.dev', NULL);
    RAISE EXCEPTION 'ASSERTION FAILED: per-listing 20/hr cap was not enforced';
  EXCEPTION WHEN too_many_connections THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'Batch 1.1 security closure SQL tests passed' AS result;
