// Authenticated reviewer / deliverable asset signed download endpoint.
// Authorization is enforced in Postgres via authorize_reviewer_asset_download();
// service-role is used solely to mint a short-lived (120s) signed URL.
import { corsHeaders, json } from "../_shared/cors.ts";
import { admin, asUser } from "../_shared/supabase.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405);
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "Invalid JSON body" }, { status: 400 });
  }

  const userClient = asUser(req);
  const { data: userData, error: authErr } = await userClient.auth.getUser();
  if (authErr || !userData?.user) {
    return json({ error: "Unauthorized" }, { status: 401 });
  }

  const deliverableId = body.deliverable_id;
  const assetId = body.asset_id;
  if (typeof deliverableId !== "string" || typeof assetId !== "string") {
    return json({ error: "deliverable_id and asset_id are required" }, { status: 400 });
  }

  const { data, error } = await userClient.rpc("authorize_reviewer_asset_download", {
    p_deliverable_id: deliverableId,
    p_asset_id: assetId,
  });

  if (error) {
    const status = error.code === "42501" ? 403 : 400;
    return json({ error: error.message }, { status });
  }

  const row = Array.isArray(data) ? data[0] : data;
  if (!row?.storage_path) {
    return json({ error: "Not authorized" }, { status: 403 });
  }

  const expiresIn = 120;
  const { data: signed, error: signErr } = await admin()
    .storage.from("studio-assets")
    .createSignedUrl(row.storage_path, expiresIn);

  if (signErr || !signed?.signedUrl) {
    return json({ error: signErr?.message ?? "Failed to create signed URL" }, { status: 500 });
  }

  return json({
    signedUrl: signed.signedUrl,
    expiresIn,
    asset: {
      id: assetId,
      title: row.title,
      file_format: row.file_format,
      file_size_bytes: row.file_size_bytes,
    },
  });
});
