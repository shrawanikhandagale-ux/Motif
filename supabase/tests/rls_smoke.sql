-- =====================================================================
-- MOTIF RLS smoke tests. Run AFTER `supabase db reset`:
--   psql "$(supabase status -o env | grep DB_URL | cut -d= -f2 | tr -d '"')" -f supabase/tests/rls_smoke.sql
-- Everything runs in one transaction and rolls back. Any failed assertion raises an exception.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.act_as(uid uuid, em text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'email', em, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.act_as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN PERFORM set_config('role', 'postgres', true); PERFORM set_config('request.jwt.claims', '', true); END $$;
CREATE OR REPLACE FUNCTION pg_temp.assert(cond boolean, msg text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF NOT coalesce(cond, false) THEN RAISE EXCEPTION 'ASSERTION FAILED: %', msg; END IF; END $$;

-- fixtures (as service) ----------------------------------------------------------------
DO $$
DECLARE a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at)
  VALUES (a, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'alice@test.dev', '{"full_name":"Alice"}', now(), now()),
         (b, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'bob@test.dev',   '{"full_name":"Bob"}',   now(), now()),
         (c, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'carol@test.dev', '{"full_name":"Carol"}', now(), now());
  PERFORM set_config('t.a', a::text, true); PERFORM set_config('t.b', b::text, true); PERFORM set_config('t.c', c::text, true);
END $$;

-- 1. signup bootstrap: profile + personal workspace + owner membership + usage row
SELECT pg_temp.assert((SELECT count(*) FROM public.profiles WHERE id IN (current_setting('t.a')::uuid, current_setting('t.b')::uuid)) = 2, 'profiles created');
SELECT pg_temp.assert((SELECT count(*) FROM public.workspaces WHERE type = 'personal' AND created_by = current_setting('t.a')::uuid) = 1, 'one personal workspace');
SELECT pg_temp.assert((SELECT role FROM public.workspace_members m JOIN public.workspaces w ON w.id = m.workspace_id
                       WHERE w.type = 'personal' AND m.user_id = current_setting('t.a')::uuid) = 'owner', 'owner membership');

-- 2. tenant isolation: Bob cannot see Alice's personal workspace or her projects
SELECT pg_temp.act_as(current_setting('t.a')::uuid, 'alice@test.dev');
SELECT public.create_studio_workspace('Alice Studio', 'alice-studio');
INSERT INTO public.projects (workspace_id, title, status, created_by)
  SELECT id, 'Secret Project', 'draft', current_setting('t.a')::uuid FROM public.workspaces WHERE slug = 'alice-studio';
SELECT pg_temp.assert((SELECT count(*) FROM public.projects) = 1, 'alice sees her project');
SELECT set_config('t.ws', (SELECT id::text FROM public.workspaces WHERE slug = 'alice-studio'), true);

SELECT pg_temp.act_as(current_setting('t.b')::uuid, 'bob@test.dev');
SELECT pg_temp.assert((SELECT count(*) FROM public.projects) = 0, 'bob cannot see alice projects');
SELECT pg_temp.assert((SELECT count(*) FROM public.workspaces WHERE slug = 'alice-studio') = 0, 'bob cannot see alice studio');

-- 3. bob cannot write into alice's workspace even if he knows its id
DO $$ BEGIN
  BEGIN
    INSERT INTO public.projects (workspace_id, title, status, created_by)
    VALUES (current_setting('t.ws')::uuid, 'Injected', 'draft', current_setting('t.b')::uuid);
    RAISE EXCEPTION 'ASSERTION FAILED: cross-tenant insert succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;   -- RLS violation = 42501
END $$;

-- 4. sensitive columns are not readable
DO $$ BEGIN
  BEGIN PERFORM email FROM public.profiles LIMIT 1; RAISE EXCEPTION 'ASSERTION FAILED: email column readable';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM token_hash FROM public.workspace_invitations LIMIT 1; RAISE EXCEPTION 'ASSERTION FAILED: token_hash readable';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- 5. personal workspace cannot be deleted (no DELETE policy match for personal => 0 rows)
SELECT pg_temp.act_as(current_setting('t.a')::uuid, 'alice@test.dev');
DELETE FROM public.workspaces WHERE type = 'personal';
SELECT pg_temp.assert((SELECT count(*) FROM public.workspaces WHERE type = 'personal') = 1, 'personal workspace survives delete');

-- 6. free plan seat cap: owner + 2 additional admin/member seats allowed; 4th seat must fail; collaborators are allowed
SELECT public.create_workspace_invitation((SELECT id FROM public.workspaces WHERE slug = 'alice-studio'), 'seat2@test.dev', 'member') IS NOT NULL;
SELECT public.create_workspace_invitation((SELECT id FROM public.workspaces WHERE slug = 'alice-studio'), 'seat3@test.dev', 'admin') IS NOT NULL;
DO $$ BEGIN
  BEGIN PERFORM public.create_workspace_invitation((SELECT id FROM public.workspaces WHERE slug = 'alice-studio'), 'bob@test.dev', 'member');
        RAISE EXCEPTION 'ASSERTION FAILED: free plan allowed a 4th seat';
  EXCEPTION WHEN check_violation THEN NULL; END;
END $$;
SELECT public.create_workspace_invitation((SELECT id FROM public.workspaces WHERE slug = 'alice-studio'), 'bob@test.dev', 'collaborator') IS NOT NULL;

-- 7. billing tables are invisible to clients
SELECT pg_temp.act_as(current_setting('t.b')::uuid, 'bob@test.dev');
DO $$ BEGIN
  BEGIN PERFORM 1 FROM public.billing_webhook_events; RAISE EXCEPTION 'ASSERTION FAILED: webhook table readable';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'RLS smoke tests passed' AS result;
