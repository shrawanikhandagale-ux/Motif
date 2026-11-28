-- =====================================================================
-- MOTIF v2.1 :: 14 Batch 1.1 Security Closure
-- Addresses Batch 1 code review findings:
--   1. Revoke direct INSERT on marketplace_inquiries from authenticated as well as anon
--   2. Preserve verified buyer_user_id from submit-inquiry Edge Function
--   3. Validate published listing BEFORE consuming Turnstile token or rate-limit budget
--   4. Add per-user rate limiting so authenticated users cannot bypass via email rotation
-- =====================================================================

-- 14.1 Revoke direct INSERT from authenticated; only service_role (submit-inquiry) may insert
REVOKE INSERT ON public.marketplace_inquiries FROM anon, authenticated;
DROP POLICY IF EXISTS inquiries_insert_auth ON public.marketplace_inquiries;
DROP POLICY IF EXISTS inquiries_insert ON public.marketplace_inquiries;

-- 14.2 Update inquiry_before_insert to preserve service-role supplied buyer_user_id
-- (submit-inquiry derives buyer_user_id strictly from verified JWT; clients cannot INSERT directly).
CREATE OR REPLACE FUNCTION private.inquiry_before_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  SELECT workspace_id INTO NEW.workspace_id
  FROM public.marketplace_listings
  WHERE id = NEW.listing_id AND is_published;

  IF NEW.workspace_id IS NULL THEN
    RAISE EXCEPTION 'Listing not found' USING ERRCODE = 'no_data_found';
  END IF;

  NEW.buyer_user_id := coalesce((SELECT auth.uid()), NEW.buyer_user_id);
  NEW.status := 'unread';
  RETURN NEW;
END $$;

-- 14.3 Replace check_and_record_inquiry_guard with published-listing pre-check & per-user limit
DROP FUNCTION IF EXISTS public.check_and_record_inquiry_guard(text, uuid, text);

CREATE OR REPLACE FUNCTION public.check_and_record_inquiry_guard(
  p_token_hash TEXT,
  p_listing_id UUID,
  p_email      TEXT,
  p_user_id    UUID DEFAULT NULL
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_now         timestamptz := timezone('utc', now());
  v_email       text := lower(trim(p_email));
  v_listing_cnt int;
  v_email_cnt   int;
  v_user_cnt    int;
BEGIN
  -- 1. Verify listing exists and is published BEFORE consuming token or rate-limit budget
  IF NOT EXISTS (
    SELECT 1 FROM public.marketplace_listings
    WHERE id = p_listing_id AND is_published = true
  ) THEN
    RAISE EXCEPTION 'Listing not found' USING ERRCODE = 'no_data_found';
  END IF;

  -- 2. Reject reused Turnstile tokens
  DELETE FROM private.turnstile_used_tokens WHERE expires_at < v_now;
  BEGIN
    INSERT INTO private.turnstile_used_tokens (token_hash, expires_at)
    VALUES (p_token_hash, v_now + interval '15 minutes');
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Verification token already used' USING ERRCODE = 'unique_violation';
  END;

  -- 3. Persistent per-listing flood limit (max 20 inquiries/hour per listing)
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

  -- 4. Persistent per-user limit for authenticated callers (blocks rotating buyer_email)
  IF p_user_id IS NOT NULL THEN
    INSERT INTO private.inquiry_rate_limits (bucket_key, window_start, request_count)
    VALUES ('user:' || p_user_id::text, v_now, 1)
    ON CONFLICT (bucket_key) DO UPDATE
      SET request_count = CASE
            WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN 1
            ELSE private.inquiry_rate_limits.request_count + 1
          END,
          window_start = CASE
            WHEN private.inquiry_rate_limits.window_start < v_now - interval '1 hour' THEN v_now
            ELSE private.inquiry_rate_limits.window_start
          END
    RETURNING request_count INTO v_user_cnt;

    IF v_user_cnt > 5 THEN
      RAISE EXCEPTION 'Too many inquiries, try again later' USING ERRCODE = 'too_many_connections';
    END IF;
  END IF;

  -- 5. Persistent per-email limit (max 5 inquiries/hour per email)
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

REVOKE ALL ON FUNCTION public.check_and_record_inquiry_guard(text, uuid, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_and_record_inquiry_guard(text, uuid, text, uuid) TO service_role;
