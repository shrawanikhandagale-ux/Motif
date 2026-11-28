// Durable external cleanup worker. Authenticated via x-worker-secret.
// Claims pending jobs from public.external_cleanup_jobs (SKIP LOCKED), executes Stripe subscription
// cancellations or Supabase Storage deletions, and records completion or exponential-backoff retry.
import { admin } from "../_shared/supabase.ts";
import { timingSafeEqual } from "../_shared/crypto.ts";

async function cancelStripeSubscription(subscriptionId: string): Promise<void> {
  const key = Deno.env.get("STRIPE_SECRET_KEY");
  if (!key) throw new Error("STRIPE_SECRET_KEY not configured");
  const base = (Deno.env.get("STRIPE_API_BASE") ?? "https://api.stripe.com").replace(/\/+$/, "");
  const res = await fetch(`${base}/v1/subscriptions/${encodeURIComponent(subscriptionId)}`, {
    method: "DELETE",
    headers: { Authorization: `Bearer ${key}` },
    signal: AbortSignal.timeout(10000),
  });
  // 404 or already canceled is idempotently safe
  if (res.status === 404) return;
  if (!res.ok) {
    const text = await res.text();
    throw new Error(`Stripe HTTP ${res.status}: ${text.slice(0, 200)}`);
  }
}

async function deleteStorageObject(db: any, bucket: string, path: string): Promise<void> {
  const { error } = await db.storage.from(bucket).remove([path]);
  if (error) throw new Error(error.message ?? "Storage remove failed");
}

async function deleteStoragePrefix(db: any, bucket: string, prefix: string): Promise<void> {
  const cleanPrefix = prefix.replace(/\/+$/, "");
  const { data: items, error: listErr } = await db.storage.from(bucket).list(cleanPrefix, { limit: 100 });
  if (listErr) throw new Error(listErr.message ?? "Storage list failed");
  if (!items || items.length === 0) return;
  const paths = items.map((item: { name: string }) => `${cleanPrefix}/${item.name}`);
  const { error: rmErr } = await db.storage.from(bucket).remove(paths);
  if (rmErr) throw new Error(rmErr.message ?? "Storage prefix remove failed");
}

Deno.serve(async (req) => {
  const secret = Deno.env.get("WORKER_SECRET") ?? "";
  if (!secret || !timingSafeEqual(req.headers.get("x-worker-secret") ?? "", secret)) {
    return new Response("Forbidden", { status: 403 });
  }

  const db = admin();
  const { data: jobs, error } = await db.rpc("claim_external_cleanup_jobs", { p_batch: 10 });
  if (error) return new Response(error.message, { status: 500 });

  const results = await Promise.allSettled(
    (jobs ?? []).map(async (job: { id: string; job_type: string; payload: Record<string, string> }) => {
      try {
        if (job.job_type === "stripe_cancel_subscription") {
          await cancelStripeSubscription(job.payload.provider_subscription_id);
        } else if (job.job_type === "storage_delete_object") {
          await deleteStorageObject(db, job.payload.bucket, job.payload.path);
        } else if (job.job_type === "storage_delete_prefix") {
          await deleteStoragePrefix(db, job.payload.bucket, job.payload.prefix);
        } else {
          throw new Error(`Unsupported cleanup job_type: ${job.job_type}`);
        }
        await db.rpc("complete_external_cleanup_job", { p_job_id: job.id, p_success: true });
      } catch (e) {
        await db.rpc("complete_external_cleanup_job", {
          p_job_id: job.id,
          p_success: false,
          p_error: String((e as Error).message ?? e),
        });
        throw e;
      }
    }),
  );

  return Response.json({
    claimed: jobs?.length ?? 0,
    failed: results.filter((r) => r.status === "rejected").length,
  });
});
