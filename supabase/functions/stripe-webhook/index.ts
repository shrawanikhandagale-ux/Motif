// Stripe -> subscriptions. Verifies HMAC-SHA256 signature against raw body, enforces 300s replay tolerance,
// uses atomic Postgres claim/dedupe in billing_webhook_events, prevents stale out-of-order overwrites,
// and tracks 7-day past_due grace via apply_stripe_subscription_state().
import { admin } from "../_shared/supabase.ts";
import { timingSafeEqual } from "../_shared/crypto.ts";

const TOLERANCE_SECONDS = 300;

async function verifyStripeSignature(payload: string, header: string, secret: string): Promise<boolean> {
  const parts = Object.fromEntries(header.split(",").map((p) => p.split("=") as [string, string]));
  const t = Number(parts["t"]);
  if (!t || Math.abs(Date.now() / 1000 - t) > TOLERANCE_SECONDS) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${t}.${payload}`));
  const expected = Array.from(new Uint8Array(mac), (b) => b.toString(16).padStart(2, "0")).join("");
  return header.split(",").filter((p) => p.startsWith("v1=")).some((p) => timingSafeEqual(p.slice(3), expected));
}

const STATUS: Record<string, string> = {
  active: "active",
  trialing: "trialing",
  past_due: "past_due",
  canceled: "canceled",
  unpaid: "unpaid",
  incomplete: "unpaid",
  incomplete_expired: "canceled",
  paused: "unpaid",
};
const iso = (s?: number | null) => (s ? new Date(s * 1000).toISOString() : null);

async function fetchStripeSubscription(subId: string): Promise<Record<string, any> | null> {
  const key = Deno.env.get("STRIPE_SECRET_KEY");
  if (!key) throw new Error("Stripe secret key not configured");
  const base = (Deno.env.get("STRIPE_API_BASE") ?? "https://api.stripe.com").replace(/\/+$/, "");
  const res = await fetch(`${base}/v1/subscriptions/${encodeURIComponent(subId)}`, {
    method: "GET",
    headers: { Authorization: `Bearer ${key}` },
    signal: AbortSignal.timeout(10000),
  });
  if (res.status === 404) return null;
  if (!res.ok) throw new Error(`Stripe GET subscription HTTP ${res.status}`);
  return await res.json();
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  const secret = Deno.env.get("STRIPE_WEBHOOK_SECRET");
  if (!secret) return new Response("Webhook secret not configured", { status: 500 });

  const payload = await req.text();
  const sig = req.headers.get("stripe-signature");
  if (!sig || !(await verifyStripeSignature(payload, sig, secret))) {
    return new Response("Invalid signature", { status: 400 });
  }

  let event: Record<string, any>;
  try {
    event = JSON.parse(payload);
  } catch {
    return new Response("Invalid JSON", { status: 400 });
  }
  if (!event?.id || !event?.type) {
    return new Response("Invalid event payload", { status: 400 });
  }

  const db = admin();
  const { data: claimResult, error: claimErr } = await db.rpc("claim_billing_webhook_event", {
    p_event_id: event.id,
    p_provider: "stripe",
    p_event_type: event.type,
    p_payload: event,
  });
  if (claimErr) {
    console.error("claim_billing_webhook_event failed", event.id, claimErr);
    return new Response("claim error", { status: 500 });
  }
  if (claimResult === "duplicate") return new Response("duplicate", { status: 200 });
  if (claimResult === "in_progress") return new Response("in progress", { status: 409 });

  try {
    let sub: Record<string, any> | null = null;
    let isAuthoritative = false;
    const eventCreated = Number(event.created ?? 0);

    if (["customer.subscription.created", "customer.subscription.updated", "customer.subscription.deleted"].includes(event.type)) {
      sub = event.data?.object ?? null;
      if (sub?.id && !event.type.endsWith("deleted")) {
        const { data: cur } = await db.from("subscriptions")
          .select("last_stripe_event_created")
          .eq("provider_subscription_id", sub.id)
          .maybeSingle();
        // Equal-second tie-breaker: fetch authoritative Stripe subscription state if Stripe key is configured
        if (cur && Number(cur.last_stripe_event_created) === eventCreated && Deno.env.get("STRIPE_SECRET_KEY")) {
          const fetched = await fetchStripeSubscription(sub.id);
          if (fetched) {
            sub = fetched;
            isAuthoritative = true;
          }
        }
      }
    } else if (event.type === "invoice.payment_failed" || event.type === "invoice.paid") {
      const inv = event.data?.object ?? {};
      if (typeof inv.subscription === "string" && inv.subscription) {
        const fetched = await fetchStripeSubscription(inv.subscription);
        if (fetched) {
          sub = fetched;
          isAuthoritative = true;
        }
      }
    } else if (event.type === "checkout.session.completed") {
      const sess = event.data?.object ?? {};
      if (sess.mode === "subscription" && typeof sess.subscription === "string" && sess.subscription) {
        const fetched = await fetchStripeSubscription(sess.subscription);
        if (fetched) {
          sub = fetched;
          isAuthoritative = true;
        }
      }
    }

    if (!sub) {
      await db.rpc("complete_billing_webhook_event", { p_event_id: event.id, p_status: "ignored" });
      return new Response("ignored", { status: 200 });
    }

    const priceId = sub.items?.data?.[0]?.price?.id;
    const { owner_type, owner_id } = sub.metadata ?? {};
    if (!owner_type || !owner_id) {
      throw new Error(`Subscription ${sub.id} missing owner metadata`);
    }

    const { data: plan, error: planErr } = await db.from("plans").select("id").eq("stripe_price_id", priceId).single();
    if (planErr || !plan) {
      throw new Error(`No plan mapped to Stripe price ${priceId}`);
    }

    const item = sub.items?.data?.[0] ?? {};
    const mappedStatus = event.type === "customer.subscription.deleted"
      ? "canceled"
      : (STATUS[sub.status] ?? "unpaid");

    const { data: applyOutcome, error: applyErr } = await db.rpc("apply_stripe_subscription_state", {
      p_event_id: event.id,
      p_event_created: eventCreated,
      p_is_authoritative: isAuthoritative,
      p_owner_type: owner_type,
      p_owner_id: owner_id,
      p_plan_id: plan.id,
      p_customer_id: sub.customer,
      p_subscription_id: sub.id,
      p_status: mappedStatus,
      p_period_start: iso(sub.current_period_start ?? item.current_period_start),
      p_period_end: iso(sub.current_period_end ?? item.current_period_end),
      p_cancel_at_period_end: !!sub.cancel_at_period_end,
    });
    if (applyErr) throw applyErr;

    return new Response(applyOutcome ?? "ok", { status: 200 });
  } catch (e) {
    console.error("stripe-webhook failed", event.id, e);
    await db.rpc("complete_billing_webhook_event", { p_event_id: event.id, p_status: "failed" });
    return new Response("processing error", { status: 500 });
  }
});
