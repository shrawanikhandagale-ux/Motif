// Authenticated, reauthenticated, idempotent account deletion endpoint.
// Requires current password verification, checks sole-owner studio blockers before deleting,
// triggers auth.admin.deleteUser() (which cascades to on_profile_delete() & external_cleanup_jobs),
// and records immutable privacy_audit_logs.
import { createClient } from "npm:@supabase/supabase-js@2";
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const userClient = asUser(req);
  const { data: { user }, error: authErr } = await userClient.auth.getUser();
  if (authErr || !user || !user.email) {
    return json({ error: "Unauthorized" }, 401);
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const password = typeof body.password === "string" ? body.password : "";
  const idempotencyKey = typeof body.idempotency_key === "string" && body.idempotency_key.trim()
    ? body.idempotency_key.trim()
    : `del-${user.id}`;

  if (!password) {
    return json({ error: "Password reauthentication is required" }, 400);
  }

  // Reauthenticate caller with their password before destructive deletion
  const reauthClient = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    auth: { persistSession: false },
  });
  const { error: reauthErr } = await reauthClient.auth.signInWithPassword({
    email: user.email,
    password,
  });
  if (reauthErr) {
    return json({ error: "Reauthentication failed" }, 401);
  }

  const db = admin();

  // Idempotency check
  const { data: existingReq } = await db
    .from("account_deletion_requests")
    .select("id, status")
    .eq("user_id", user.id)
    .eq("idempotency_key", idempotencyKey)
    .maybeSingle();

  if (existingReq?.status === "completed") {
    return json({ deleted: true, idempotent: true });
  }

  const { data: reqRow, error: insErr } = await db
    .from("account_deletion_requests")
    .upsert(
      { user_id: user.id, idempotency_key: idempotencyKey, status: "pending", error_message: null },
      { onConflict: "user_id,idempotency_key" },
    )
    .select("id")
    .single();

  if (insErr || !reqRow) {
    return json({ error: "Failed to record deletion request" }, 500);
  }

  await db.from("privacy_audit_logs").insert({
    user_id: user.id,
    action: "account_delete_requested",
    details: { request_id: reqRow.id },
  });

  // Precheck sole-owner studio workspaces
  const { data: checkRows, error: chkErr } = await db.rpc("check_account_deletable", { p_user_id: user.id });
  const check = Array.isArray(checkRows) ? checkRows[0] : checkRows;
  if (chkErr) {
    await db.from("account_deletion_requests").update({ status: "failed", error_message: chkErr.message }).eq("id", reqRow.id);
    return json({ error: chkErr.message }, 500);
  }
  if (!check?.can_delete) {
    await db.from("account_deletion_requests").update({
      status: "blocked",
      error_message: "Sole owner of studio workspace(s)",
    }).eq("id", reqRow.id);
    await db.from("privacy_audit_logs").insert({
      user_id: user.id,
      action: "account_delete_blocked",
      details: { blocking_workspaces: check?.blocking_workspaces ?? [] },
    });
    return json({
      error: "Transfer or delete the studio workspaces you solely own before deleting this account",
      blocking_workspaces: check?.blocking_workspaces ?? [],
    }, 409);
  }

  // Delete auth user -> cascades to profiles -> on_profile_delete() handles personal cleanup + outbox jobs
  const { error: delErr } = await db.auth.admin.deleteUser(user.id);
  if (delErr) {
    await db.from("account_deletion_requests").update({
      status: "failed",
      error_message: delErr.message,
    }).eq("id", reqRow.id);
    await db.from("privacy_audit_logs").insert({
      user_id: user.id,
      action: "account_delete_failed",
      details: { error: delErr.message },
    });
    return json({ error: delErr.message }, 500);
  }

  await db.from("account_deletion_requests").update({
    status: "completed",
    completed_at: new Date().toISOString(),
  }).eq("id", reqRow.id);
  await db.from("privacy_audit_logs").insert({
    user_id: user.id,
    action: "account_delete_completed",
    details: { request_id: reqRow.id },
  });

  return json({ deleted: true, request_id: reqRow.id });
});
