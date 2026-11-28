-- =====================================================================
-- MOTIF v2.1 :: 12 Service-role bridge to private.channel_connection_secrets
-- The private schema is invisible to PostgREST, so Edge Functions reach the encrypted
-- token table only through these two RPCs, which are executable by service_role ONLY.
-- bytea values travel as '\x<hex>' strings.
-- =====================================================================
CREATE OR REPLACE FUNCTION public.get_channel_secret(p_workspace_id UUID, p_channel TEXT)
RETURNS TABLE (channel_connection_id UUID, encrypted_access_token BYTEA, encrypted_refresh_token BYTEA,
               iv BYTEA, key_id TEXT, token_expires_at TIMESTAMPTZ)
LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT s.channel_connection_id, s.encrypted_access_token, s.encrypted_refresh_token, s.iv, s.key_id, s.token_expires_at
  FROM public.channel_connections c
  JOIN private.channel_connection_secrets s ON s.channel_connection_id = c.id
  WHERE c.workspace_id = p_workspace_id AND c.channel = p_channel AND c.status = 'connected';
$$;

CREATE OR REPLACE FUNCTION public.set_channel_secret(
  p_workspace_id UUID, p_channel TEXT, p_access BYTEA, p_refresh BYTEA, p_iv BYTEA, p_key_id TEXT, p_expires TIMESTAMPTZ)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_conn uuid;
BEGIN
  SELECT id INTO v_conn FROM public.channel_connections WHERE workspace_id = p_workspace_id AND channel = p_channel;
  IF v_conn IS NULL THEN RAISE EXCEPTION 'No channel connection for % / %', p_workspace_id, p_channel; END IF;
  INSERT INTO private.channel_connection_secrets (channel_connection_id, encrypted_access_token, encrypted_refresh_token, iv, key_id, token_expires_at)
  VALUES (v_conn, p_access, p_refresh, p_iv, p_key_id, p_expires)
  ON CONFLICT (channel_connection_id) DO UPDATE
    SET encrypted_access_token = EXCLUDED.encrypted_access_token, encrypted_refresh_token = EXCLUDED.encrypted_refresh_token,
        iv = EXCLUDED.iv, key_id = EXCLUDED.key_id, token_expires_at = EXCLUDED.token_expires_at, updated_at = timezone('utc', now());
END $$;

REVOKE ALL ON FUNCTION public.get_channel_secret(uuid, text), public.set_channel_secret(uuid, text, bytea, bytea, bytea, text, timestamptz)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_channel_secret(uuid, text), public.set_channel_secret(uuid, text, bytea, bytea, bytea, text, timestamptz) TO service_role;

CREATE TRIGGER channel_secrets_set_updated_at BEFORE UPDATE ON private.channel_connection_secrets
  FOR EACH ROW EXECUTE FUNCTION private.set_updated_at();
