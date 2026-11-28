// Stripe -> subscriptions. Verifies the HMAC signature, rejects events older than 300s (replay guard),
// and is idempotent through billing_webhook_events (event id = primary key).
// The DB trigger `subscriptions_sync_plan` then updates workspaces.plan_id, so entitlements follow billing.
import { admin } from "../_shared/supabase.ts";
import { timingSafeEqual } from "../_shared/crypto.ts";

const TOLERANCE_SECONDS = 300;

async function verifyStripeSignature(payload: string, header: string, secret: string) {
  const parts = Object.fromEntries(header.split(",").map((p) => p.split("=") as [string, string]));
  const t = Number(parts["t"]);
  if (!t || Math.abs(Date.now() / 1000 - t) > TOLERANCE_SECONDS) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${t}.${payload}`));
  const expected = Array.from(new Uint8Array(mac), (b) => b.toString(16).padStart(2, "0")).join("");
  // header may carry several v1 signatures (secret rotation)
  return header.split(",").filter((p) => p.startsWith("v1=")).some((p) => timingSafeEqual(p.slice(3), expected));
}

const STATUS: Record<string, string> = {
  active: "active", trialing: "trialing", past_due: "past_due", canceled: "canceled", unpaid: "unpaid",
  incomplete: "unpaid", incomplete_expired: "canceled", paused: "unpaid",
};
const iso = (s?: number) => (s ? new Date(s * 1000).toISOString() : null);

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });
  const payload = await req.text();
  const sig = req.headers.get("stripe-signature");
  if (!sig || !(await verifyStripeSignature(payload, sig, Deno.env.get("STRIPE_WEBHOOK_SECRET")!))) {
    return new Response("Invalid signature", { status: 400 });
  }

  const event = JSON.parse(payload);
  const db = admin();

  // Idempotency: already processed? acknowledge and stop.
  const { data: existing } = await db.from("billing_webhook_events").select("status").eq("id", event.id).maybeSingle();
  if (existing && existing.status !== "failed") return new Response("duplicate", { status: 200 });
  await db.from("billing_webhook_events").upsert(
    { id: event.id, provider: "stripe", event_type: event.type, payload: event, status: "failed" },
    { onConflict: "id" },
  );

  try {
    let outcome: "processed" | "ignored" = "ignored";

    if (["customer.subscription.created", "customer.subscription.updated", "customer.subscription.deleted"].includes(event.type)) {
      const sub = event.data.object;
      const priceId = sub.items?.data?.[0]?.price?.id;
      const { owner_type, owner_id } = sub.metadata ?? {};
      if (!owner_type || !owner_id) throw new Error(`Subscription ${sub.id} has no owner metadata`);

      const { data: plan, error: planErr } = await db.from("plans").select("id").eq("stripe_price_id", priceId).single();
      if (planErr || !plan) throw new Error(`No plan mapped to Stripe price ${priceId}`);

      const item = sub.items?.data?.[0] ?? {};
      const { error } = await db.from("subscriptions").upsert({
        owner_type, owner_id, plan_id: plan.id, provider: "stripe",
        provider_customer_id: sub.customer, provider_subscription_id: sub.id,
        status: event.type.endsWith("deleted") ? "canceled" : (STATUS[sub.status] ?? "unpaid"),
        current_period_start: iso(sub.current_period_start ?? item.current_period_start),
        current_period_end: iso(sub.current_period_end ?? item.current_period_end),
        cancel_at_period_end: !!sub.cancel_at_period_end,
      }, { onConflict: "provider_subscription_id" });
      if (error) throw error;
      outcome = "processed";
    }

    await db.from("billing_webhook_events").update({ status: outcome, processed_at: new Date().toISOString() }).eq("id", event.id);
    return new Response("ok", { status: 200 });
  } catch (e) {
    console.error("stripe-webhook failed", event.id, e);
    return new Response("processing error", { status: 500 });   // Stripe will retry; row stays 'failed'
  }
});
