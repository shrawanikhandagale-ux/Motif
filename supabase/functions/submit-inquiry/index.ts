// Public & authenticated marketplace inquiry submission endpoint.
// Verifies published listing first, verifies Cloudflare Turnstile token server-side (5s timeout + hostname check),
// derives authenticated buyer_user_id strictly from verified JWT, enforces persistent DB guards, and inserts via service_role.
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const TURNSTILE_VERIFY_URL = Deno.env.get("TURNSTILE_VERIFY_URL") ?? "https://challenges.cloudflare.com/turnstile/v0/siteverify";
const TURNSTILE_TIMEOUT_MS = 5000;

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(input));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

function getExpectedHostname(): string | null {
  const explicit = Deno.env.get("TURNSTILE_EXPECTED_HOSTNAME")?.trim().toLowerCase();
  if (explicit) return explicit;
  try {
    return new URL(Deno.env.get("ALLOWED_ORIGIN") ?? "http://localhost:5173").hostname.toLowerCase();
  } catch {
    return null;
  }
}

async function verifyTurnstile(token: string): Promise<boolean> {
  const secret = Deno.env.get("TURNSTILE_SECRET_KEY");
  const expectedHostname = getExpectedHostname();
  if (!secret || !expectedHostname) {
    return false; // fail closed
  }

  try {
    const res = await fetch(TURNSTILE_VERIFY_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ secret, response: token }),
      signal: AbortSignal.timeout(TURNSTILE_TIMEOUT_MS),
    });
    if (!res.ok) return false;
    const data = await res.json();
    if (data?.success !== true) return false;
    if (typeof data?.hostname !== "string" || data.hostname.toLowerCase() !== expectedHostname) {
      return false;
    }
    return true;
  } catch {
    return false; // fail closed on timeout, network error, or malformed JSON
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  try {
    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return json({ error: "Invalid JSON payload" }, 400);
    }

    const listingId = typeof body.listing_id === "string" ? body.listing_id.trim() : "";
    const buyerEmail = typeof body.buyer_email === "string" ? body.buyer_email.trim().toLowerCase() : "";
    const subject = typeof body.subject === "string" ? body.subject.trim() : "";
    const message = typeof body.message === "string" ? body.message.trim() : "";
    const turnstileToken = typeof body.turnstile_token === "string" ? body.turnstile_token.trim() : "";

    if (!UUID_RE.test(listingId)) return json({ error: "Invalid listing_id" }, 400);
    if (!EMAIL_RE.test(buyerEmail) || buyerEmail.length > 254) return json({ error: "Invalid buyer_email" }, 400);
    if (subject.length < 1 || subject.length > 200) return json({ error: "Subject must be 1-200 characters" }, 400);
    if (message.length < 1 || message.length > 4000) return json({ error: "Message must be 1-4000 characters" }, 400);
    if (!turnstileToken) return json({ error: "Missing verification token" }, 400);

    // Derive authenticated user strictly from verified JWT if Authorization header is present
    let verifiedUserId: string | null = null;
    if (req.headers.get("Authorization")) {
      const { data: { user }, error: authErr } = await asUser(req).auth.getUser();
      if (authErr || !user) return json({ error: "Invalid authorization token" }, 401);
      verifiedUserId = user.id;
    }

    const db = admin();

    // 1. Verify published listing BEFORE consuming Turnstile token or rate-limit budget
    const { data: listing } = await db
      .from("marketplace_listings")
      .select("id")
      .eq("id", listingId)
      .eq("is_published", true)
      .maybeSingle();

    if (!listing) {
      return json({ error: "Listing not found" }, 404);
    }

    // 2. Verify Turnstile token server-side (timeout + hostname check; fail closed)
    const verified = await verifyTurnstile(turnstileToken);
    if (!verified) {
      return json({ error: "Verification failed" }, 403);
    }

    // 3. Atomic DB token-replay + per-listing + per-user + per-email rate limits
    const tokenHash = await sha256Hex(turnstileToken);
    const { error: guardErr } = await db.rpc("check_and_record_inquiry_guard", {
      p_token_hash: tokenHash,
      p_listing_id: listingId,
      p_email: buyerEmail,
      p_user_id: verifiedUserId,
    });

    if (guardErr) {
      if (guardErr.code === "P0002") return json({ error: "Listing not found" }, 404);
      if (guardErr.code === "23505") return json({ error: "Verification token already used" }, 403);
      if (guardErr.code === "53300") return json({ error: "Too many requests, please try again later" }, 429);
      console.error("inquiry guard error", guardErr.code);
      return json({ error: "Unable to process inquiry" }, 400);
    }

    // 4. Insert inquiry via service_role; buyer_user_id comes strictly from verified JWT
    const { data, error: insertErr } = await db
      .from("marketplace_inquiries")
      .insert({
        listing_id: listingId,
        buyer_email: buyerEmail,
        buyer_user_id: verifiedUserId,
        subject,
        message,
      })
      .select("id")
      .single();

    if (insertErr) {
      if (insertErr.code === "P0002") return json({ error: "Listing not found" }, 404);
      if (insertErr.code === "53300") return json({ error: "Too many requests, please try again later" }, 429);
      console.error("inquiry insert error", insertErr.code);
      return json({ error: "Unable to submit inquiry" }, 400);
    }

    return json({ ok: true, id: data.id }, 201);
  } catch (e) {
    console.error("submit-inquiry error", (e as Error).message);
    return json({ error: "Internal server error" }, 500);
  }
});
