// AES-256-GCM token encryption (spec section 7). Key lives ONLY in function env (TOKEN_ENCRYPTION_KEY,
// base64 of 32 random bytes:  openssl rand -base64 32).  key_id supports rotation: add TOKEN_ENCRYPTION_KEY_V2 etc.
const keyFor = async (keyId: string) => {
  const raw = Deno.env.get(keyId === "v1" ? "TOKEN_ENCRYPTION_KEY" : `TOKEN_ENCRYPTION_KEY_${keyId.toUpperCase()}`);
  if (!raw) throw new Error(`Missing encryption key for ${keyId}`);
  return crypto.subtle.importKey("raw", Uint8Array.from(atob(raw), (c) => c.charCodeAt(0)), "AES-GCM", false, ["encrypt", "decrypt"]);
};

export const CURRENT_KEY_ID = "v1";

export async function encrypt(plain: string, keyId = CURRENT_KEY_ID) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await keyFor(keyId), new TextEncoder().encode(plain));
  return { ciphertext: new Uint8Array(ct), iv, keyId };
}

export async function decrypt(ciphertext: Uint8Array, iv: Uint8Array, keyId: string) {
  const pt = await crypto.subtle.decrypt({ name: "AES-GCM", iv }, await keyFor(keyId), ciphertext);
  return new TextDecoder().decode(pt);
}

// PostgREST bytea <-> Uint8Array
export const toBytea = (u: Uint8Array) => "\\x" + Array.from(u, (b) => b.toString(16).padStart(2, "0")).join("");
export const fromBytea = (s: string | null) =>
  s ? Uint8Array.from(s.replace(/^\\x/, "").match(/.{2}/g) ?? [], (h) => parseInt(h, 16)) : null;

export const timingSafeEqual = (a: string, b: string) => {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  if (x.length !== y.length) return false;
  let d = 0;
  for (let i = 0; i < x.length; i++) d |= x[i] ^ y[i];
  return d === 0;
};
