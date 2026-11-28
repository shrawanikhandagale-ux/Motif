-- =====================================================================
-- MOTIF v2.1 :: 01 Foundation
-- Extensions, private schema, default-privilege lockdown, shared helpers
-- =====================================================================
CREATE EXTENSION IF NOT EXISTS pgcrypto  WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS pg_cron;                     -- partitions, retention, insights

CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated, service_role;

-- Safety check (spec 3.1): FORCE RLS also binds the table owner. Our SECURITY DEFINER
-- helpers are owned by `postgres`, which on Supabase has BYPASSRLS. If that is ever not
-- true, every policy would recurse/deny, so fail loudly at migration time instead.
DO $$
BEGIN
  IF NOT (SELECT rolbypassrls OR rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    RAISE EXCEPTION 'Role % lacks BYPASSRLS; SECURITY DEFINER helpers would be blocked by FORCE RLS', current_user;
  END IF;
END $$;

-- Lock down: new tables/functions in public are NOT auto-granted to API roles.
-- Every table gets explicit GRANTs in migration 08 (least privilege).
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES    FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM anon, authenticated, PUBLIC;

-- Shared trigger functions ---------------------------------------------------
CREATE OR REPLACE FUNCTION private.set_updated_at()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  NEW.updated_at := timezone('utc', now());
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.prevent_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION '% on % is not permitted (immutable log)', TG_OP, TG_TABLE_NAME
    USING ERRCODE = 'insufficient_privilege';
END $$;

-- Invalid-UUID-safe cast (used by storage policies so malformed paths deny, not 500)
CREATE OR REPLACE FUNCTION private.safe_uuid(v text)
RETURNS uuid LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
BEGIN
  RETURN v::uuid;
EXCEPTION WHEN others THEN
  RETURN NULL;
END $$;

-- Platform admin = server-set app_metadata claim (users cannot edit app_metadata)
CREATE OR REPLACE FUNCTION private.is_platform_admin()
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce((SELECT auth.jwt()) -> 'app_metadata' ->> 'platform_role', '') = 'admin';
$$;
