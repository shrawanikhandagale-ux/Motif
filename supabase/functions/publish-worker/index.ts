// Publishing queue worker. Invoke every minute (pg_cron + pg_net, see README) with header x-worker-secret.
// Per job: claim (SKIP LOCKED) -> open tokens -> refresh+rotate if expiring -> publish via adapter -> complete.
// Retries (30s, 5m, 30m) and the failure notification live in Postgres (complete_publishing_job + trigger).
import { admin } from "../_shared/supabase.ts";
import { timingSafeEqual } from "../_shared/crypto.ts";
import { openTokens, sealTokens } from "../_shared/tokens.ts";
import { adapters, type Post } from "./adapters.ts";

const REFRESH_WINDOW_MS = 10 * 60 * 1000;

Deno.serve(async (req) => {
  const secret = Deno.env.get("WORKER_SECRET") ?? "";
  if (!secret || !timingSafeEqual(req.headers.get("x-worker-secret") ?? "", secret)) return new Response("Forbidden", { status: 403 });

  const db = admin();
  const { data: jobs, error } = await db.rpc("claim_publishing_jobs", { p_batch: 10 });
  if (error) return new Response(error.message, { status: 500 });

  const results = await Promise.allSettled((jobs ?? []).map(async (job: any) => {
    try {
      const adapter = adapters[job.channel];
      if (!adapter) throw new Error(`No adapter for channel ${job.channel}`);

      const { data: post } = await db.from("content_posts").select("id, title, caption, channel")
        .eq("id", job.content_post_id).eq("workspace_id", job.workspace_id).single();
      if (!post) throw new Error("Post no longer exists");

      let tokens = await openTokens(db, job.workspace_id, job.channel);
      if (!tokens) throw new Error("Channel is not connected");

      // Rotation (spec 7): exchange the refresh token and persist the NEW pair immediately.
      if (tokens.expiresAt && tokens.expiresAt.getTime() - Date.now() < REFRESH_WINDOW_MS) {
        if (!tokens.refreshToken) throw new Error("Token expired and no refresh token stored");
        tokens = await adapter.refresh(tokens.refreshToken);
        await sealTokens(db, job.workspace_id, job.channel, tokens);
      }

      await adapter.publish(tokens, post as Post);
      await db.rpc("complete_publishing_job", { p_job_id: job.id, p_success: true });
    } catch (e) {
      await db.rpc("complete_publishing_job", { p_job_id: job.id, p_success: false, p_error: String((e as Error).message ?? e) });
      throw e;
    }
  }));

  return Response.json({ claimed: jobs?.length ?? 0, failed: results.filter((r) => r.status === "rejected").length });
});
