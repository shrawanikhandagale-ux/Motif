// Workspace invitation email delivery via Resend + atomic durable outbox (invitation_email_jobs).
// Dual mode:
//   1. Authenticated owner/admin POST { workspace_id, email, role, client_id? } -> create_workspace_invitation()
//      atomically creates the invitation + outbox job, then claims and attempts immediate Resend delivery.
//   2. Worker POST with x-worker-secret -> claims pending/retryable outbox jobs (SKIP LOCKED) and delivers via Resend.
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";
import { timingSafeEqual } from "../_shared/crypto.ts";

class PermanentEmailError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "PermanentEmailError";
  }
}

function escapeHtml(raw: string): string {
  return raw
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

async function sendViaResend(recipient: string, workspaceName: string, role: string, token: string): Promise<void> {
  const apiKey = Deno.env.get("RESEND_API_KEY");
  if (!apiKey) throw new Error("RESEND_API_KEY not configured");
  const base = (Deno.env.get("RESEND_API_BASE") ?? "https://api.resend.com").replace(/\/+$/, "");
  const from = Deno.env.get("RESEND_FROM_EMAIL") ?? "MOTIF <noreply@motif.app>";
  const appOrigin = (Deno.env.get("ALLOWED_ORIGIN") ?? "http://localhost:5173").replace(/\/+$/, "");
  const acceptUrl = `${appOrigin}/invitations?token=${encodeURIComponent(token)}`;
  const safeWs = escapeHtml(workspaceName);
  const safeRole = escapeHtml(role);

  const res = await fetch(`${base}/emails`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      from,
      to: [recipient],
      subject: `You're invited to ${workspaceName} on MOTIF`,
      html: `<p>You have been invited to join <strong>${safeWs}</strong> as <strong>${safeRole}</strong>.</p><p><a href="${acceptUrl}">Accept Invitation</a></p>`,
    }),
    signal: AbortSignal.timeout(10000),
  });

  if (!res.ok) {
    const text = await res.text().catch(() => "");
    const msg = `Resend HTTP ${res.status}: ${text.slice(0, 200)}`;
    // 4xx (except 429 rate-limit) are permanent provider/validation failures
    if (res.status >= 400 && res.status < 500 && res.status !== 429) {
      throw new PermanentEmailError(msg);
    }
    throw new Error(msg);
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const workerHeader = req.headers.get("x-worker-secret");
  const db = admin();

  // Mode 2: Worker outbox drain
  if (workerHeader !== null) {
    const secret = Deno.env.get("WORKER_SECRET") ?? "";
    if (!secret || !timingSafeEqual(workerHeader, secret)) {
      return json({ error: "Forbidden" }, 403);
    }

    const { data: jobs, error } = await db.rpc("claim_invitation_email_jobs", { p_batch: 10 });
    if (error) return json({ error: error.message }, 500);

    const results = await Promise.allSettled(
      (jobs ?? []).map(async (job: { id: string; recipient_email: string; workspace_name: string; role: string; invite_token: string | null }) => {
        try {
          if (!job.invite_token) throw new PermanentEmailError("Missing invite token");
          await sendViaResend(job.recipient_email, job.workspace_name, job.role, job.invite_token);
          await db.rpc("complete_invitation_email_job", { p_job_id: job.id, p_success: true });
        } catch (e) {
          await db.rpc("complete_invitation_email_job", {
            p_job_id: job.id,
            p_success: false,
            p_error: String((e as Error).message ?? e),
            p_permanent: e instanceof PermanentEmailError,
          });
          throw e;
        }
      }),
    );

    return json({
      claimed: jobs?.length ?? 0,
      failed: results.filter((r) => r.status === "rejected").length,
    });
  }

  // Mode 1: Authenticated owner/admin creates invitation (atomically enqueues outbox job)
  const userClient = asUser(req);
  const { data: { user }, error: authErr } = await userClient.auth.getUser();
  if (authErr || !user) {
    return json({ error: "Unauthorized" }, 401);
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const { workspace_id, email, role, client_id } = body ?? {};
  if (typeof workspace_id !== "string" || typeof email !== "string" || typeof role !== "string") {
    return json({ error: "workspace_id, email, and role are required" }, 400);
  }

  const { data: token, error: invErr } = await userClient.rpc("create_workspace_invitation", {
    p_workspace_id: workspace_id,
    p_email: email,
    p_role: role,
    p_client_id: typeof client_id === "string" ? client_id : null,
  });
  if (invErr || !token) {
    const status = invErr?.code === "42501" ? 403 : 400;
    return json({ error: invErr?.message ?? "Failed to create invitation" }, status);
  }

  // Claim the atomically-enqueued job for best-effort immediate delivery
  const { data: claimed, error: claimErr } = await db.rpc("claim_invitation_email_job_by_token", { p_token: token });
  const job = Array.isArray(claimed) ? claimed[0] : claimed;
  if (claimErr || !job) {
    return json({ queued: true, delivery: "queued" });
  }

  let delivery = "sent";
  try {
    await sendViaResend(job.recipient_email, job.workspace_name, job.role, token);
    await db.rpc("complete_invitation_email_job", { p_job_id: job.id, p_success: true });
  } catch (e) {
    const isPerm = e instanceof PermanentEmailError;
    delivery = isPerm ? "failed" : "queued";
    await db.rpc("complete_invitation_email_job", {
      p_job_id: job.id,
      p_success: false,
      p_error: String((e as Error).message ?? e),
      p_permanent: isPerm,
    });
  }

  return json({ queued: true, job_id: job.id, delivery });
});
