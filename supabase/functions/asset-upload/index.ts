// Authenticated asset upload lifecycle endpoint: reserve, commit, release.
// All authorization and quota accounting run in Postgres RPCs as the calling user;
// service-role is used solely to mint the signed upload URL for the reserved path.
import { admin, asUser } from "../_shared/supabase.ts";

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return Response.json({ error: "Method not allowed" }, { status: 405 });
  }

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return Response.json({ error: "Invalid JSON body" }, { status: 400 });
  }

  const userClient = asUser(req);
  const { data: userData, error: authErr } = await userClient.auth.getUser();
  if (authErr || !userData?.user) {
    return Response.json({ error: "Unauthorized" }, { status: 401 });
  }

  const action = body.action;
  if (action === "reserve") {
    const { data, error } = await userClient.rpc("reserve_asset_upload", {
      p_workspace_id: body.workspace_id,
      p_project_id: body.project_id,
      p_file_size_bytes: body.file_size_bytes,
      p_mime_type: body.mime_type,
      p_filename: body.filename,
      p_replace_asset_id: body.replace_asset_id ?? null,
    });
    if (error) {
      const status = error.code === "42501" ? 403 : 400;
      return Response.json({ error: error.message }, { status });
    }
    const row = Array.isArray(data) ? data[0] : data;
    if (!row?.storage_path) {
      return Response.json({ error: "Reservation failed" }, { status: 500 });
    }
    const { data: signed, error: signErr } = await admin()
      .storage.from("studio-assets")
      .createSignedUploadUrl(row.storage_path);
    if (signErr || !signed) {
      await userClient.rpc("release_asset_upload", { p_reservation_id: row.reservation_id });
      return Response.json({ error: signErr?.message ?? "Failed to create signed upload URL" }, { status: 500 });
    }
    return Response.json({
      reservation_id: row.reservation_id,
      asset_id: row.asset_id,
      storage_path: row.storage_path,
      reserved_bytes: row.reserved_bytes,
      expires_at: row.expires_at,
      signed_upload: signed,
    });
  }

  if (action === "commit") {
    const { data: assetId, error } = await userClient.rpc("commit_asset_upload", {
      p_reservation_id: body.reservation_id,
      p_title: body.title ?? "",
      p_type: body.type ?? "document",
      p_file_format: body.file_format ?? "bin",
      p_status: body.status ?? "draft",
    });
    if (error) {
      const status = error.code === "42501" ? 403 : 400;
      return Response.json({ error: error.message }, { status });
    }
    return Response.json({ asset_id: assetId });
  }

  if (action === "release") {
    const { data: released, error } = await userClient.rpc("release_asset_upload", {
      p_reservation_id: body.reservation_id,
    });
    if (error) {
      const status = error.code === "42501" ? 403 : 400;
      return Response.json({ error: error.message }, { status });
    }
    return Response.json({ released: Boolean(released) });
  }

  return Response.json({ error: "Unsupported action" }, { status: 400 });
});
