-- =====================================================================
-- MOTIF Batch 4 Billing, 7-Day Grace Period & Entitlements SQL Tests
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
-- 1. Entitlement catalog values (Free + Paid)
-- =====================================================================
DO $$
BEGIN
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='max_active_projects') = 5, 'free max_active_projects=5');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='storage_bytes') = 262144000, 'free storage_bytes=250MiB');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='max_active_clients') = 5, 'free max_active_clients=5');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='max_published_listings') = 3, 'free max_published_listings=3');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='max_seats') = 3, 'free max_seats=3');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='max_collaborators') = 3, 'free max_collaborators=3');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='free' AND feature_key='auto_publishing') = 0, 'free auto_publishing=0');

  -- Paid plans new keys = -1, existing limits preserved
  PERFORM pg_temp.assert((SELECT count(*) FROM public.feature_entitlements WHERE plan_id IN ('creator_pro','studio_starter','studio_scale') AND feature_key IN ('max_active_clients','max_published_listings','max_collaborators') AND entitlement_value = -1) = 9, 'paid plans unlimited new keys');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='creator_pro' AND feature_key='storage_bytes') = 10737418240, 'creator_pro 10GiB preserved');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='creator_pro' AND feature_key='max_seats') = 1, 'creator_pro 1 seat preserved');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='studio_starter' AND feature_key='storage_bytes') = 26843545600, 'studio_starter 25GiB preserved');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='studio_starter' AND feature_key='max_seats') = 5, 'studio_starter 5 seats preserved');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='studio_scale' AND feature_key='storage_bytes') = 107374182400, 'studio_scale 100GiB preserved');
  PERFORM pg_temp.assert((SELECT entitlement_value FROM public.feature_entitlements WHERE plan_id='studio_scale' AND feature_key='max_seats') = -1, 'studio_scale unlimited seats preserved');
END $$;

-- =====================================================================
-- 2. Free-tier server-side enforcement (projects, storage, clients, listings, seats, collaborators, auto_publishing)
-- =====================================================================
DO $$
DECLARE
  u_own uuid := gen_random_uuid();
  u_m1  uuid := gen_random_uuid();
  u_m2  uuid := gen_random_uuid();
  u_m3  uuid := gen_random_uuid();
  u_c1  uuid := gen_random_uuid();
  u_c2  uuid := gen_random_uuid();
  u_c3  uuid := gen_random_uuid();
  u_c4  uuid := gen_random_uuid();
  v_ws  uuid;
  v_p1  uuid;
  v_tok text;
  v_r1  record;
  i     int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4own@test.dev', '{"full_name":"B4 Own"}', now(), now()),
    (u_m1,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4m1@test.dev',  '{"full_name":"B4 M1"}',  now(), now()),
    (u_m2,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4m2@test.dev',  '{"full_name":"B4 M2"}',  now(), now()),
    (u_m3,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4m3@test.dev',  '{"full_name":"B4 M3"}',  now(), now()),
    (u_c1,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4c1@test.dev',  '{"full_name":"B4 C1"}',  now(), now()),
    (u_c2,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4c2@test.dev',  '{"full_name":"B4 C2"}',  now(), now()),
    (u_c3,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4c3@test.dev',  '{"full_name":"B4 C3"}',  now(), now()),
    (u_c4,  '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4c4@test.dev',  '{"full_name":"B4 C4"}',  now(), now());

  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B4 Free Studio', 'b4-free-studio');

  -- 5 active projects allowed, 6th blocked, completed doesn't count
  FOR i IN 1..5 LOOP
    INSERT INTO public.projects (workspace_id, title, status, created_by)
    VALUES (v_ws, 'Proj ' || i, 'in_progress', u_own) RETURNING id INTO v_p1;
  END LOOP;
  BEGIN
    INSERT INTO public.projects (workspace_id, title, status, created_by)
    VALUES (v_ws, 'Proj 6', 'in_progress', u_own);
    RAISE EXCEPTION 'ASSERTION FAILED: 6th active project allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;
  INSERT INTO public.projects (workspace_id, title, status, created_by)
  VALUES (v_ws, 'Proj Completed', 'completed', u_own);

  -- 250 MiB storage limit (with Batch 3 reservation)
  SELECT * INTO v_r1 FROM public.reserve_asset_upload(v_ws, v_p1, 100000000, 'image/png', 'p1.png');
  SELECT * INTO v_r1 FROM public.reserve_asset_upload(v_ws, v_p1, 100000000, 'image/png', 'p2.png');
  BEGIN
    PERFORM public.reserve_asset_upload(v_ws, v_p1, 62144001, 'image/png', 'over250.png');
    RAISE EXCEPTION 'ASSERTION FAILED: >250MiB storage reservation allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;
  SELECT * INTO v_r1 FROM public.reserve_asset_upload(v_ws, v_p1, 62144000, 'image/png', 'exact250.png');

  -- 5 active clients allowed, 6th blocked, soft-deleted doesn't count
  FOR i IN 1..5 LOOP
    INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
    VALUES (v_ws, 'Client ' || i, 'Design', 'active', 'cl' || i || '@test.dev');
  END LOOP;
  BEGIN
    INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
    VALUES (v_ws, 'Client 6', 'Design', 'active', 'cl6@test.dev');
    RAISE EXCEPTION 'ASSERTION FAILED: 6th active client allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- 3 published marketplace listings allowed, 4th blocked, draft allowed
  FOR i IN 1..3 LOOP
    INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, is_published)
    VALUES (v_ws, u_own, 'List ' || i, 'b4-list-' || i, 'Tag', 'Desc', 'template', true);
  END LOOP;
  BEGIN
    INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, is_published)
    VALUES (v_ws, u_own, 'List 4', 'b4-list-4', 'Tag', 'Desc', 'template', true);
    RAISE EXCEPTION 'ASSERTION FAILED: 4th published listing allowed';
  EXCEPTION WHEN check_violation THEN NULL; END;
  INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, is_published)
  VALUES (v_ws, u_own, 'List Draft', 'b4-list-draft', 'Tag', 'Desc', 'template', false);

  -- Owner + 2 additional admin/member seats (pending invites reserve seats)
  v_tok := public.create_workspace_invitation(v_ws, 'b4m1@test.dev', 'member');
  PERFORM pg_temp.act_as(u_m1, 'b4m1@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b4m2@test.dev', 'admin'); -- pending reserves 3rd seat
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'b4m3@test.dev', 'member');
    RAISE EXCEPTION 'ASSERTION FAILED: 4th seat invite allowed on free';
  EXCEPTION WHEN check_violation THEN NULL; END;
  PERFORM pg_temp.act_as(u_m2, 'b4m2@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- 3 collaborators allowed separately from seats (pending invites reserve collaborator slots)
  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b4c1@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_c1, 'b4c1@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b4c2@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_c2, 'b4c2@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  v_tok := public.create_workspace_invitation(v_ws, 'b4c3@test.dev', 'collaborator'); -- pending reserves 3rd collab
  BEGIN
    PERFORM public.create_workspace_invitation(v_ws, 'b4c4@test.dev', 'collaborator');
    RAISE EXCEPTION 'ASSERTION FAILED: 4th collaborator invite allowed on free';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Revoking pending collaborator invite frees slot
  PERFORM public.revoke_workspace_invitation((SELECT id FROM public.workspace_invitations WHERE workspace_id=v_ws AND email='b4c3@test.dev' AND status='pending'));
  v_tok := public.create_workspace_invitation(v_ws, 'b4c4@test.dev', 'collaborator');
  PERFORM pg_temp.act_as(u_c4, 'b4c4@test.dev');
  PERFORM public.accept_workspace_invitation(v_tok);

  -- Role change from collaborator -> member blocked when seats full
  PERFORM pg_temp.act_as(u_own, 'b4own@test.dev');
  BEGIN
    UPDATE public.workspace_members SET role = 'member' WHERE workspace_id = v_ws AND user_id = u_c1;
    RAISE EXCEPTION 'ASSERTION FAILED: collaborator->member bypassed seat limit';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Auto-publishing blocked on Free
  BEGIN
    INSERT INTO public.publishing_jobs (workspace_id, content_post_id, channel, scheduled_for)
    VALUES (v_ws, gen_random_uuid(), 'Instagram', now());
    RAISE EXCEPTION 'ASSERTION FAILED: auto_publishing allowed on free';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- =====================================================================
-- 3. 7-day past_due grace period, repeated past_due, recovery & over-limit downgrade
-- =====================================================================
DO $$
DECLARE
  u_own uuid := gen_random_uuid();
  v_ws  uuid;
  v_sub text := 'sub_b4_grace_1';
  v_t0  timestamptz := timezone('utc', now()) - interval '2 days';
  v_pd1 timestamptz;
  v_pd2 timestamptz;
  i     int;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b4grace@test.dev', '{"full_name":"B4 Grace"}', now(), now());

  PERFORM pg_temp.act_as(u_own, 'b4grace@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B4 Grace Studio', 'b4-grace-studio');

  -- Activate studio_starter via webhook RPC
  PERFORM pg_temp.act_as_service();
  PERFORM public.claim_billing_webhook_event('evt_1', 'stripe', 'customer.subscription.created', '{}'::jsonb);
  PERFORM public.apply_stripe_subscription_state(
    'evt_1', extract(epoch from v_t0)::bigint, false,
    'workspace', v_ws, 'studio_starter', 'cus_b4_1', v_sub, 'active',
    v_t0, v_t0 + interval '30 days', false
  );
  PERFORM pg_temp.assert((SELECT plan_id FROM public.workspaces WHERE id = v_ws) = 'studio_starter', 'upgraded to studio_starter');

  -- Create 7 active clients while on studio_starter (exceeds Free cap of 5)
  PERFORM pg_temp.act_as(u_own, 'b4grace@test.dev');
  FOR i IN 1..7 LOOP
    INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
    VALUES (v_ws, 'PaidClient ' || i, 'Design', 'active', 'pc' || i || '@test.dev');
  END LOOP;

  -- First past_due transition -> records past_due_since, preserves studio_starter
  PERFORM pg_temp.act_as_service();
  PERFORM public.claim_billing_webhook_event('evt_2', 'stripe', 'customer.subscription.updated', '{}'::jsonb);
  PERFORM public.apply_stripe_subscription_state(
    'evt_2', extract(epoch from (v_t0 + interval '1 hour'))::bigint, false,
    'workspace', v_ws, 'studio_starter', 'cus_b4_1', v_sub, 'past_due',
    v_t0, v_t0 + interval '30 days', false
  );
  SELECT past_due_since INTO v_pd1 FROM public.subscriptions WHERE provider_subscription_id = v_sub;
  PERFORM pg_temp.assert(v_pd1 IS NOT NULL, 'past_due_since recorded');
  PERFORM pg_temp.assert((SELECT plan_id FROM public.workspaces WHERE id = v_ws) = 'studio_starter', 'paid plan preserved during grace');

  -- Repeated past_due webhook -> preserves original past_due_since
  PERFORM public.claim_billing_webhook_event('evt_3', 'stripe', 'customer.subscription.updated', '{}'::jsonb);
  PERFORM public.apply_stripe_subscription_state(
    'evt_3', extract(epoch from (v_t0 + interval '2 days'))::bigint, false,
    'workspace', v_ws, 'studio_starter', 'cus_b4_1', v_sub, 'past_due',
    v_t0, v_t0 + interval '30 days', false
  );
  SELECT past_due_since INTO v_pd2 FROM public.subscriptions WHERE provider_subscription_id = v_sub;
  PERFORM pg_temp.assert(v_pd2 = v_pd1, 'repeated past_due preserves original timestamp');

  -- At 6 days 23 hours -> enforce_past_due_grace keeps paid plan
  UPDATE public.subscriptions SET past_due_since = timezone('utc', now()) - interval '6 days 23 hours' WHERE provider_subscription_id = v_sub;
  PERFORM private.enforce_past_due_grace();
  PERFORM pg_temp.assert((SELECT plan_id FROM public.workspaces WHERE id = v_ws) = 'studio_starter', '<7 days stays paid');

  -- At 7 days 1 minute -> enforce_past_due_grace downgrades to free, retains 7 clients, blocks 8th
  UPDATE public.subscriptions SET past_due_since = timezone('utc', now()) - interval '7 days 1 minute' WHERE provider_subscription_id = v_sub;
  PERFORM private.enforce_past_due_grace();
  PERFORM pg_temp.assert((SELECT plan_id FROM public.workspaces WHERE id = v_ws) = 'free', '>=7 days downgraded to free');
  PERFORM pg_temp.assert((SELECT count(*) FROM public.clients WHERE workspace_id = v_ws AND deleted_at IS NULL) = 7, 'over-limit clients retained on downgrade');

  PERFORM pg_temp.act_as(u_own, 'b4grace@test.dev');
  -- Editing existing over-limit client still allowed
  UPDATE public.clients SET name = 'PaidClient 1 Edited' WHERE workspace_id = v_ws AND name = 'PaidClient 1';
  -- Creating new client blocked
  BEGIN
    INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
    VALUES (v_ws, 'Client 8', 'Design', 'active', 'pc8@test.dev');
    RAISE EXCEPTION 'ASSERTION FAILED: over-limit client insert allowed after downgrade';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- Payment recovery (active) -> clears past_due_since and restores studio_starter
  PERFORM pg_temp.act_as_service();
  PERFORM public.claim_billing_webhook_event('evt_4', 'stripe', 'customer.subscription.updated', '{}'::jsonb);
  PERFORM public.apply_stripe_subscription_state(
    'evt_4', extract(epoch from timezone('utc', now()))::bigint, false,
    'workspace', v_ws, 'studio_starter', 'cus_b4_1', v_sub, 'active',
    v_t0, v_t0 + interval '30 days', false
  );
  PERFORM pg_temp.assert((SELECT past_due_since FROM public.subscriptions WHERE provider_subscription_id = v_sub) IS NULL, 'recovery clears past_due_since');
  PERFORM pg_temp.assert((SELECT plan_id FROM public.workspaces WHERE id = v_ws) = 'studio_starter', 'recovery restores studio_starter');
END $$;

ROLLBACK;
SELECT 'Batch 4 billing and entitlements SQL tests passed' AS result;
