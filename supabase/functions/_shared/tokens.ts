// The schema has ONE `iv` column per row, and reusing a GCM nonce under the same key for two
// plaintexts breaks AES-GCM. So both tokens are sealed together as a single JSON blob under one
// fresh IV, stored in encrypted_access_token; encrypted_refresh_token stays NULL.
import { CURRENT_KEY_ID, decrypt, encrypt, fromBytea, toBytea } from "./crypto.ts";

export type Tokens = { accessToken: string; refreshToken: string | null; expiresAt: Date | null };

export async function sealTokens(db: any, workspaceId: string, channel: string, t: Tokens) {
  const sealed = await encrypt(JSON.stringify({ a: t.accessToken, r: t.refreshToken }), CURRENT_KEY_ID);
  const { error } = await db.rpc("set_channel_secret", {
    p_workspace_id: workspaceId, p_channel: channel,
    p_access: toBytea(sealed.ciphertext), p_refresh: null, p_iv: toBytea(sealed.iv),
    p_key_id: sealed.keyId, p_expires: t.expiresAt?.toISOString() ?? null,
  });
  if (error) throw error;
}

export async function openTokens(db: any, workspaceId: string, channel: string): Promise<Tokens | null> {
  const { data, error } = await db.rpc("get_channel_secret", { p_workspace_id: workspaceId, p_channel: channel });
  if (error) throw error;
  const row = data?.[0];
  if (!row?.encrypted_access_token) return null;
  const { a, r } = JSON.parse(await decrypt(fromBytea(row.encrypted_access_token)!, fromBytea(row.iv)!, row.key_id));
  return { accessToken: a, refreshToken: r ?? null, expiresAt: row.token_expires_at ? new Date(row.token_expires_at) : null };
}
