// Authenticated endpoint. Body: { action: "checkout", plan_id, workspace_id?, return_url? } | { action: "portal", workspace_id?, return_url? }
// Authorisation is decided by RLS: we query as the caller, so a non-admin cannot pass the role check.
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";

async function stripePost(path: string, params: Record<string, string>, idempotencyKey?: string) {
  const key = Deno.env.get("STRIPE_SECRET_KEY");
  if (!key) throw new Error("STRIPE_SECRET_KEY not configured");
  const base = (Deno.env.get("STRIPE_API_BASE") ?? "https://api.stripe.com").replace(/\/+$/, "");
  const headers: Record<string, string> = {
    Authorization: `Bearer ${key}`,
    "Content-Type": "application/x-www-form-urlencoded",
  };
  if (idempotencyKey) headers["Idempotency-Key"] = idempotencyKey;

  const res = await fetch(`${base}/v1/${path}`, {
    method: "POST",
    headers,
    body: new URLSearchParams(params),
    signal: AbortSignal.timeout(10000),
  });

  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    const msg = (data as { error?: { message?: string } })?.error?.message ?? `Stripe HTTP ${res.status}`;
    const err = new Error(msg);
    (err as Error & { status?: number }).status = 502;
    throw err;
  }
  return data as Record<string, unknown>;
}

export function validateReturnUrl(rawReturnUrl: unknown, rawAllowedOrigin: string): string | null {
  let allowed: URL;
  try {
    allowed = new URL(rawAllowedOrigin);
  } catch {
    return null;
  }

  if (rawReturnUrl === undefined || rawReturnUrl === null) {
    return allowed.origin;
  }
  if (typeof rawReturnUrl !== "string" || rawReturnUrl.trim() === "") {
    return null;
  }

  let parsed: URL;
  try {
    parsed = new URL(rawReturnUrl);
  } catch {
    return null;
  }

  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return null;
  }
  if (allowed.protocol === "https:" && parsed.protocol !== "https:") {
    return null;
  }
  if (parsed.origin !== allowed.origin) {
    return null;
  }
  return parsed.toString();
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  try {
    if (!Deno.env.get("STRIPE_SECRET_KEY")) {
      return json({ error: "Billing not configured" }, 500);
    }

    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return json({ error: "Invalid JSON body" }, 400);
    }

    const { action, plan_id, workspace_id, return_url } = body ?? {};
    if (action !== "checkout" && action !== "portal") {
      return json({ error: "Invalid or missing action. Expected 'checkout' or 'portal'." }, 400);
    }

    const rawOrigin = Deno.env.get("ALLOWED_ORIGIN") ?? "http://localhost:5173";
    const safeReturnUrl = validateReturnUrl(return_url, rawOrigin);
    if (!safeReturnUrl) {
      return json({ error: "return_url must be a valid URL matching the allowed app origin" }, 400);
    }

    const user = asUser(req);
    const { data: { user: me } } = await user.auth.getUser();
    if (!me) return json({ error: "Unauthenticated" }, 401);

    const db = admin();
    let ownerType: "user" | "workspace" = "user", ownerId = me.id;
    if (typeof workspace_id === "string" && workspace_id.length > 0) {
      const { data: m } = await user.from("workspace_members").select("role").eq("workspace_id", workspace_id).eq("user_id", me.id).maybeSingle();
      if (!m || !["owner", "admin"].includes(m.role)) return json({ error: "Only workspace owners/admins can manage billing" }, 403);
      ownerType = "workspace"; ownerId = workspace_id;
    }

    const { data: existing } = await db.from("subscriptions").select("provider_customer_id")
      .eq("owner_type", ownerType).eq("owner_id", ownerId).order("created_at", { ascending: false }).limit(1).maybeSingle();

    if (action === "portal") {
      if (!existing?.provider_customer_id) return json({ error: "No billing account yet" }, 404);
      const s = await stripePost("billing_portal/sessions", {
        customer: existing.provider_customer_id,
        return_url: safeReturnUrl,
      });
      if (typeof s.url !== "string" || !s.url) return json({ error: "Stripe portal session missing URL" }, 502);
      return json({ url: s.url });
    }

    if (typeof plan_id !== "string" || !plan_id) {
      return json({ error: "Missing plan_id" }, 400);
    }

    const { data: plan } = await db.from("plans").select("id, target_type, stripe_price_id, is_active").eq("id", plan_id).maybeSingle();
    if (!plan?.is_active || !plan.stripe_price_id || plan.target_type !== ownerType) {
      return json({ error: "Plan not available for this account" }, 400);
    }

    const { data: live } = await db.from("subscriptions").select("id").eq("owner_type", ownerType).eq("owner_id", ownerId)
      .in("status", ["active", "trialing", "past_due"]).maybeSingle();
    if (live) return json({ error: "Already subscribed. Use the billing portal to change plans." }, 409);

    const sep = safeReturnUrl.includes("?") ? "&" : "?";
    const minuteBucket = Math.floor(Date.now() / 60000);
    const idempKey = `checkout:${ownerType}:${ownerId}:${plan.id}:${minuteBucket}`;
    const session = await stripePost(
      "checkout/sessions",
      {
        mode: "subscription",
        "line_items[0][price]": plan.stripe_price_id,
        "line_items[0][quantity]": "1",
        success_url: `${safeReturnUrl}${sep}checkout=success`,
        cancel_url: `${safeReturnUrl}${sep}checkout=cancelled`,
        client_reference_id: ownerId,
        "subscription_data[metadata][owner_type]": ownerType,
        "subscription_data[metadata][owner_id]": ownerId,
        ...(existing?.provider_customer_id ? { customer: existing.provider_customer_id } : { customer_email: me.email! }),
      },
      idempKey,
    );
    if (typeof session.url !== "string" || !session.url) {
      return json({ error: "Stripe checkout session missing URL" }, 502);
    }
    return json({ url: session.url });
  } catch (e) {
    const err = e as Error & { status?: number };
    if (err.status === 502 || err.name === "TimeoutError" || err.name === "AbortError") {
      return json({ error: "Billing provider unavailable" }, 502);
    }
    console.error("create-checkout-session error", e);
    return json({ error: "Internal error" }, 500);
  }
});
