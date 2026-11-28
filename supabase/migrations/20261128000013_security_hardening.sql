-- =====================================================================
-- MOTIF v2.1 :: 13 Security Hardening (Batch 1)
-- Fixes:
--   SEC-02: Collaborator project update privilege escalation guard
--   AUTH-01: Bounded personal workspace name in handle_new_user()
--   SEC-05: Revoke direct anon INSERT on marketplace_inquiries + Turnstile/rate-limit guard RPC
-- =====================================================================

-- ---------------------------------------------------------------------
-- 13.1 SEC-02: Collaborator project update guard
-- Collaborators assigned via project_assignees may edit creative working fields
-- (title, summary, tags, non-completing status) but NEVER mark projects completed
-- (which fires projects_prove_skills) or modify administrative/ownership fields.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.project_update_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_role text := private.get_workspace_role(NEW.workspace_id);
BEGIN
  IF v_role = 'collaborator' THEN
    IF OLD.status = 'completed' AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'Collaborators cannot reopen completed projects'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.status = 'completed' AND OLD.status <> 'completed' THEN
      RAISE EXCEPTION 'Collaborators cannot mark projects completed'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF (to_jsonb(NEW) - 'title' - 'summary' - 'tags' - 'status' - 'updated_at') IS DISTINCT FROM
       (to_jsonb(OLD) - 'title' - 'summary' - 'tags' - 'status' - 'updated_at') THEN
      RAISE EXCEPTION 'Collaborators may only edit title, summary, tags, and non-completing status'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION private.project_update_guard() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER projects_update_guard BEFORE UPDATE ON public.projects
  FOR EACH ROW EXECUTE FUNCTION private.project_update_guard();

-- ---------------------------------------------------------------------
-- 13.2 AUTH-01: Bounded personal workspace name on signup
-- Preserves full_name on public.profiles while bounding workspaces.name <= 80 chars.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.handle_new_user()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_email   text := coalesce(lower(NEW.email), NEW.id::text || '@no-email.motif.invalid');
  v_name    text := coalesce(NULLIF(trim(NEW.raw_user_meta_data ->> 'full_name'), ''),
                             NULLIF(trim(NEW.raw_user_meta_data ->> 'name'), ''),
                             NULLIF(split_part(v_email, '@', 1), ''),
                             'Creator');
  v_ws_base text := coalesce(NULLIF(trim(left(v_name, 68)), ''), 'Personal');
  v_base    text := regexp_replace(lower(coalesce(NULLIF(NEW.raw_user_meta_data ->> 'handle', ''), split_part(v_email, '@', 1))),
                                   '[^a-z0-9_]', '', 'g');
  v_handle  text;
BEGIN
  IF char_length(v_base) < 3 THEN v_base := rpad(v_base, 3, 'x'); END IF;
  v_base := left(v_base, 24);
  v_handle := v_base;
  WHILE EXISTS (SELECT 1 FROM public.profiles WHERE handle = v_handle) LOOP
    v_handle := v_base || '_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 4);
  END LOOP;

  INSERT INTO public.profiles (id, email, full_name, handle)
  VALUES (NEW.id, v_email, v_name, v_handle);

  INSERT INTO public.workspaces (name, slug, type, created_by)
  VALUES (v_ws_base || '''s Workspace',
          'p-' || replace(v_handle, '_', '-') || '-' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 6),
          'personal', NEW.id);
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------
-- 13.3 SEC-05: Marketplace inquiry protection
-- Revoke direct anon INSERT; route anonymous inquiries through submit-inquiry Edge Function.
-- Persistent Turnstile token replay guard + layered rate limiting in private schema.
-- ---------------------------------------------------------------------
REVOKE INSERT ON public.marketplace_inquiries FROM anon;

DROP POLICY IF EXISTS inquiries_insert ON public.marketplace_inquiries;
CREATE POLICY inquiries_insert_auth ON public.marketplace_inquiries
  FOR INSERT TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.marketplace_listings l WHERE l.id = listing_id AND l.is_published));

CREATE TABLE IF NOT EXISTS private.turnstile_used_tokens (
  token_hash TEXT PRIMARY KEY,
  expires_at TIMESTAMPTZ NOT NULL
);
REVOKE ALL ON private.turnstile_used_tokens FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.turnstile_used_tokens TO service_role;

CREATE TABLE IF NOT EXISTS private.inquiry_rate_limits (
  bucket_key    TEXT PRIMARY KEY,
  window_start  TIMESTAMPTZ NOT NULL,
  request_count INT NOT NULL DEFAULT 1
);
REVOKE ALL ON private.inquiry_rate_limits FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.inquiry_rate_limits TO service_role;

CREATE OR REPLACE FUNCTION public.check_and_record_inquiry_guard(
  p_token_hash TEXT,
  p_listing_id UUID,
  p_email      TEXT
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_now          timestamptz := timezone('utc', now());
  v_email        text := lower(trim(p_email));
  v_listing_cnt  int;
  v_email_cnt    int;
BEGIN
  -- 1. Reject reused Turnstile tokens
  DELETE FROM private.turnstile_used_tokens WHERE expires_at < v_now;
  BEGIN
    INSERT INTO private.turnstile_used_tokens (token_hash, expires_at)
    VALUES (p_token_hash, v_now + interval '15 minutes');
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Verification token already used' USING ERRCODE = 'unique_violation';
  END;

  -- 2. Persistent per-listing flood limit (max 20 inquiries/hour per listing)
  INSERT INTO private.inquiry_rate_limits (bucket_key, window_start, request_count)
  VALUES ('listing:' || p_listing_id::text, v_now, 1)
  ON CONFLICT (bucket_key) DO UPDATE
    SET request_count = CASE
          WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN 1
          ELSE private.inquiry_rate_limits.request_count + 1
        END,
        window_start = CASE
          WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN v_now
          ELSE private.inquiry_rate_limits.window_start
        END
  RETURNING request_count INTO v_listing_cnt;

  IF v_listing_cnt > 20 THEN
    RAISE EXCEPTION 'Rate limit exceeded for listing' USING ERRCODE = 'too_many_connections';
  END IF;

  -- 3. Persistent per-email limit (max 5 inquiries/hour per email)
  INSERT INTO private.inquiry_rate_limits (bucket_key, window_start, request_count)
  VALUES ('email:' || v_email, v_now, 1)
  ON CONFLICT (bucket_key) DO UPDATE
    SET request_count = CASE
          WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN 1
          ELSE private.inquiry_rate_limits.request_count + 1
        END,
        window_start = CASE
          WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN v_now
          ELSE private.inquiry_rate_limits.window_start
        END
  RETURNING request_count INTO v_email_cnt;

  IF v_email_cnt > 5 THEN
    RAISE EXCEPTION 'Too many inquiries, try again later' USING ERRCODE = 'too_many_connections';
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.check_and_record_inquiry_guard(text, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_and_record_inquiry_guard(text, uuid, text) TO service_role;
