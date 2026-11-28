// Authenticated user data export endpoint (JSON metadata + short-lived 300s signed asset URLs).
// Runs get_user_data_export() as the calling user (SECURITY INVOKER + RLS) so no unauthorized
// records or staff notes can ever leak; mints temporary signed URLs without exposing raw storage paths.
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const userClient = asUser(req);
  const { data: { user }, error: authErr } = await userClient.auth.getUser();
  if (authErr || !user) {
    return json({ error: "Unauthorized" }, 401);
  }

  let body: Record<string, unknown> = {};
  try {
    const txt = await req.text();
    if (txt.trim()) body = JSON.parse(txt);
  } catch {
    return json({ error: "Invalid JSON body" }, 400);
  }

  const workspaceId = typeof body.workspace_id === "string" && body.workspace_id ? body.workspace_id : null;
  const limit = typeof body.limit === "number" ? body.limit : 200;
  const offset = typeof body.offset === "number" ? body.offset : 0;

  const { data: exported, error: expErr } = await userClient.rpc("get_user_data_export", {
    p_workspace_id: workspaceId,
    p_limit: limit,
    p_offset: offset,
  });
  if (expErr || !exported) {
    return json({ error: expErr?.message ?? "Export failed" }, 400);
  }

  const db = admin();
  const expiresIn = 300;
  const rawAssets = Array.isArray((exported as { assets?: unknown[] }).assets)
    ? ((exported as { assets: Record<string, unknown>[] }).assets)
    : [];

  const signedAssets = await Promise.all(
    rawAssets.map(async (asset) => {
      const storagePath = typeof asset.storage_path === "string" ? asset.storage_path : null;
      let signedUrl: string | null = null;
      if (storagePath) {
        const { data: signed } = await db.storage.from("studio-assets").createSignedUrl(storagePath, expiresIn);
        signedUrl = signed?.signedUrl ?? null;
      }
      const { storage_path: _omitted, ...safeMeta } = asset;
      return {
        ...safeMeta,
        signed_url: signedUrl,
        expires_in: signedUrl ? expiresIn : null,
      };
    }),
  );

  await db.from("privacy_audit_logs").insert({
    user_id: user.id,
    action: "data_export_completed",
    workspace_id: workspaceId,
    details: { asset_count: signedAssets.length, limit, offset },
  });

  return json({
    ...exported,
    assets: signedAssets,
  });
});
