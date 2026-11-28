-- =====================================================================
-- MOTIF v2.1 :: 16 Storage Quota Reservations, Replacement & Reviewer Downloads (Batch 3)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 16.1 Quota reservation accounting on usage_records
-- ---------------------------------------------------------------------
ALTER TABLE public.usage_records
  ADD COLUMN IF NOT EXISTS reserved_bytes BIGINT NOT NULL DEFAULT 0 CHECK (reserved_bytes >= 0);

CREATE TABLE public.storage_upload_reservations (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id        UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  project_id          UUID NOT NULL,
  asset_id            UUID NOT NULL,
  replace_asset_id    UUID,
  old_storage_path    TEXT,
  old_file_size_bytes BIGINT NOT NULL DEFAULT 0 CHECK (old_file_size_bytes >= 0),
  requested_bytes     BIGINT NOT NULL CHECK (requested_bytes > 0 AND requested_bytes <= 104857600),
  reserved_bytes      BIGINT NOT NULL CHECK (reserved_bytes >= 0),
  storage_path        TEXT NOT NULL UNIQUE,
  mime_type           TEXT NOT NULL,
  created_by          UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status              TEXT NOT NULL DEFAULT 'reserved'
                      CHECK (status IN ('reserved', 'committed', 'released', 'expired')),
  expires_at          TIMESTAMPTZ NOT NULL DEFAULT (timezone('utc', now()) + interval '15 minutes'),
  committed_at        TIMESTAMPTZ,
  released_at         TIMESTAMPTZ,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  CONSTRAINT reservations_project_tenant_fk FOREIGN KEY (project_id, workspace_id)
    REFERENCES public.projects(id, workspace_id) ON DELETE CASCADE,
  CONSTRAINT reservations_replace_asset_fk FOREIGN KEY (replace_asset_id, workspace_id)
    REFERENCES public.assets(id, workspace_id) ON DELETE SET NULL (replace_asset_id),
  CONSTRAINT reservations_storage_path_tenant_ck CHECK (storage_path LIKE workspace_id::text || '/projects/' || project_id::text || '/%')
);

CREATE INDEX storage_reservations_ws_status_idx
  ON public.storage_upload_reservations (workspace_id, status, expires_at);
CREATE UNIQUE INDEX storage_reservations_one_active_replace_uk
  ON public.storage_upload_reservations (replace_asset_id)
  WHERE replace_asset_id IS NOT NULL AND status = 'reserved';

ALTER TABLE public.storage_upload_reservations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.storage_upload_reservations FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.storage_upload_reservations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.storage_upload_reservations TO authenticated;
GRANT ALL ON public.storage_upload_reservations TO service_role;

CREATE POLICY storage_reservations_select ON public.storage_upload_reservations
  FOR SELECT TO authenticated
  USING (
    created_by = (SELECT auth.uid())
    OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
  );

-- Helper: expire stale reservations for a workspace (or all workspaces when NULL)
CREATE OR REPLACE FUNCTION private.expire_storage_reservations(p_workspace_id UUID DEFAULT NULL)
RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_rec RECORD;
  v_count INT := 0;
BEGIN
  FOR v_rec IN
    SELECT id, workspace_id, reserved_bytes, storage_path
      FROM public.storage_upload_reservations
     WHERE status = 'reserved'
       AND expires_at < timezone('utc', now())
       AND (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
     FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.storage_upload_reservations
       SET status = 'expired',
           released_at = timezone('utc', now())
     WHERE id = v_rec.id;

    IF v_rec.reserved_bytes > 0 THEN
      UPDATE public.usage_records
         SET reserved_bytes = greatest(0, reserved_bytes - v_rec.reserved_bytes),
             updated_at = timezone('utc', now())
       WHERE owner_type = 'workspace' AND owner_id = v_rec.workspace_id;
    END IF;

    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
    VALUES (
      'storage_delete_object',
      'storage_delete:studio-assets:' || v_rec.storage_path,
      jsonb_build_object('bucket', 'studio-assets', 'path', v_rec.storage_path)
    )
    ON CONFLICT (dedupe_key) DO NOTHING;

    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END $$;

REVOKE ALL ON FUNCTION private.expire_storage_reservations(uuid) FROM PUBLIC, anon, authenticated;

-- Update asset_quota_guard() so direct inserts/updates also respect reserved_bytes
CREATE OR REPLACE FUNCTION private.asset_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_cap      bigint;
  v_used     bigint;
  v_reserved bigint;
  v_delta    bigint;
BEGIN
  v_delta := CASE WHEN NEW.deleted_at IS NULL THEN NEW.file_size_bytes ELSE 0 END
           - CASE WHEN TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL THEN OLD.file_size_bytes ELSE 0 END;
  IF v_delta <= 0 THEN RETURN NEW; END IF;

  v_cap := private.entitlement(NEW.workspace_id, 'storage_bytes');
  IF v_cap <> -1 THEN
    INSERT INTO public.usage_records (owner_type, owner_id)
    VALUES ('workspace', NEW.workspace_id)
    ON CONFLICT (owner_type, owner_id) DO NOTHING;

    SELECT storage_bytes_used, reserved_bytes
      INTO v_used, v_reserved
      FROM public.usage_records
     WHERE owner_type = 'workspace' AND owner_id = NEW.workspace_id
       FOR UPDATE;

    IF coalesce(current_setting('motif.from_reservation', true), '') = 'on' THEN
      IF coalesce(v_used, 0) + v_delta > v_cap THEN
        RAISE EXCEPTION 'Storage quota exceeded for this plan' USING ERRCODE = 'check_violation';
      END IF;
    ELSE
      IF coalesce(v_used, 0) + coalesce(v_reserved, 0) + v_delta > v_cap THEN
        RAISE EXCEPTION 'Storage quota exceeded for this plan' USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------
-- 16.2 Atomic reserve, commit, and release RPCs
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reserve_asset_upload(
  p_workspace_id     UUID,
  p_project_id       UUID,
  p_file_size_bytes  BIGINT,
  p_mime_type        TEXT,
  p_filename         TEXT,
  p_replace_asset_id UUID DEFAULT NULL
)
RETURNS TABLE (
  reservation_id UUID,
  asset_id       UUID,
  storage_path   TEXT,
  reserved_bytes BIGINT,
  expires_at     TIMESTAMPTZ
) LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid        uuid := (SELECT auth.uid());
  v_role       text;
  v_proj_del   timestamptz;
  v_clean_name text;
  v_cap        bigint;
  v_used       bigint;
  v_reserved   bigint;
  v_old_size   bigint := 0;
  v_old_path   text;
  v_old_proj   uuid;
  v_old_del    timestamptz;
  v_old_owner  uuid;
  v_net_res    bigint;
  v_res_id     uuid := gen_random_uuid();
  v_asset_id   uuid;
  v_path       text;
  v_exp        timestamptz := timezone('utc', now()) + interval '15 minutes';
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_file_size_bytes IS NULL OR p_file_size_bytes <= 0 OR p_file_size_bytes > 104857600 THEN
    RAISE EXCEPTION 'File size must be between 1 byte and 100 MB' USING ERRCODE = 'check_violation';
  END IF;

  IF p_mime_type IS NULL OR p_mime_type NOT IN (
    'image/jpeg','image/png','image/webp','image/gif','image/svg+xml',
    'application/pdf','application/zip','application/x-zip-compressed',
    'application/postscript','font/otf','font/ttf','font/woff','font/woff2'
  ) THEN
    RAISE EXCEPTION 'Unsupported MIME type: %', coalesce(p_mime_type, 'null') USING ERRCODE = 'check_violation';
  END IF;

  -- Strip path separators & traversal tokens
  v_clean_name := regexp_replace(coalesce(p_filename, ''), '^.*[/\\]', '');
  v_clean_name := regexp_replace(v_clean_name, '[^A-Za-z0-9._-]', '_', 'g');
  v_clean_name := ltrim(v_clean_name, '.');
  IF char_length(v_clean_name) = 0 OR char_length(v_clean_name) > 120 THEN
    RAISE EXCEPTION 'Invalid filename' USING ERRCODE = 'check_violation';
  END IF;

  -- Authorize workspace/project access (coalesce handles NULL role for non-members)
  v_role := private.get_workspace_role(p_workspace_id);
  IF NOT (
    coalesce(v_role IN ('owner','admin','member'), false)
    OR coalesce(private.collab_can_access_project(p_workspace_id, p_project_id), false)
  ) THEN
    RAISE EXCEPTION 'Not authorized to upload to this project' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT deleted_at INTO v_proj_del
    FROM public.projects
   WHERE id = p_project_id AND workspace_id = p_workspace_id;
  IF NOT FOUND OR v_proj_del IS NOT NULL THEN
    RAISE EXCEPTION 'Project not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  -- Serialize workspace quota accounting
  INSERT INTO public.usage_records (owner_type, owner_id)
  VALUES ('workspace', p_workspace_id)
  ON CONFLICT (owner_type, owner_id) DO NOTHING;

  SELECT storage_bytes_used, public.usage_records.reserved_bytes
    INTO v_used, v_reserved
    FROM public.usage_records
   WHERE owner_type = 'workspace' AND owner_id = p_workspace_id
     FOR UPDATE;

  -- Reclaim any expired reservations for this workspace first
  PERFORM private.expire_storage_reservations(p_workspace_id);

  SELECT storage_bytes_used, public.usage_records.reserved_bytes
    INTO v_used, v_reserved
    FROM public.usage_records
   WHERE owner_type = 'workspace' AND owner_id = p_workspace_id;

  IF p_replace_asset_id IS NOT NULL THEN
    SELECT a.project_id, a.file_size_bytes, a.storage_path, a.deleted_at, a.created_by
      INTO v_old_proj, v_old_size, v_old_path, v_old_del, v_old_owner
      FROM public.assets a
     WHERE a.id = p_replace_asset_id AND a.workspace_id = p_workspace_id
       FOR UPDATE;

    IF NOT FOUND OR v_old_del IS NOT NULL OR v_old_proj <> p_project_id THEN
      RAISE EXCEPTION 'Target asset for replacement not found in project' USING ERRCODE = 'check_violation';
    END IF;
    IF v_role NOT IN ('owner','admin','member') AND v_old_owner IS DISTINCT FROM v_uid THEN
      RAISE EXCEPTION 'Collaborators can only replace assets they created' USING ERRCODE = 'insufficient_privilege';
    END IF;
    v_asset_id := p_replace_asset_id;
  ELSE
    v_asset_id := gen_random_uuid();
  END IF;

  v_net_res := greatest(0, p_file_size_bytes - v_old_size);
  v_cap := private.entitlement(p_workspace_id, 'storage_bytes');
  IF v_cap <> -1 AND (coalesce(v_used, 0) + coalesce(v_reserved, 0) + v_net_res) > v_cap THEN
    RAISE EXCEPTION 'Storage quota exceeded for this plan' USING ERRCODE = 'check_violation';
  END IF;

  v_path := p_workspace_id::text || '/projects/' || p_project_id::text || '/' || v_asset_id::text || '/' || v_res_id::text || '_' || v_clean_name;

  IF v_net_res > 0 THEN
    UPDATE public.usage_records
       SET reserved_bytes = public.usage_records.reserved_bytes + v_net_res,
           updated_at = timezone('utc', now())
     WHERE owner_type = 'workspace' AND owner_id = p_workspace_id;
  END IF;

  INSERT INTO public.storage_upload_reservations (
    id, workspace_id, project_id, asset_id, replace_asset_id,
    old_storage_path, old_file_size_bytes, requested_bytes, reserved_bytes,
    storage_path, mime_type, created_by, status, expires_at
  ) VALUES (
    v_res_id, p_workspace_id, p_project_id, v_asset_id, p_replace_asset_id,
    v_old_path, v_old_size, p_file_size_bytes, v_net_res,
    v_path, p_mime_type, v_uid, 'reserved', v_exp
  );

  RETURN QUERY SELECT v_res_id, v_asset_id, v_path, v_net_res, v_exp;
END $$;

CREATE OR REPLACE FUNCTION public.commit_asset_upload(
  p_reservation_id UUID,
  p_title          TEXT,
  p_type           TEXT,
  p_file_format    TEXT,
  p_status         TEXT DEFAULT 'draft'
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid      uuid := (SELECT auth.uid());
  v_res      public.storage_upload_reservations%ROWTYPE;
  v_role     text;
  v_obj_size bigint;
  v_final_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_res
    FROM public.storage_upload_reservations
   WHERE id = p_reservation_id
     FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Upload reservation not found' USING ERRCODE = 'no_data_found';
  END IF;

  v_role := private.get_workspace_role(v_res.workspace_id);
  IF v_res.created_by <> v_uid AND coalesce(v_role, '') NOT IN ('owner','admin','member') THEN
    RAISE EXCEPTION 'Not authorized to commit this upload' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Idempotent repeat commit
  IF v_res.status = 'committed' THEN
    RETURN v_res.asset_id;
  END IF;

  IF v_res.status <> 'reserved' OR v_res.expires_at < timezone('utc', now()) THEN
    PERFORM private.expire_storage_reservations(v_res.workspace_id);
    RAISE EXCEPTION 'Upload reservation expired or released' USING ERRCODE = 'check_violation';
  END IF;

  -- Verify object exists in studio-assets and did not exceed reserved size
  SELECT coalesce((o.metadata ->> 'size')::bigint, v_res.requested_bytes)
    INTO v_obj_size
    FROM storage.objects o
   WHERE o.bucket_id = 'studio-assets' AND o.name = v_res.storage_path;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Uploaded object not found in storage' USING ERRCODE = 'check_violation';
  END IF;
  IF v_obj_size > v_res.requested_bytes THEN
    RAISE EXCEPTION 'Uploaded object exceeds reserved byte count' USING ERRCODE = 'check_violation';
  END IF;

  -- Lock usage_records and release reserved_bytes into committed asset usage
  PERFORM 1 FROM public.usage_records
   WHERE owner_type = 'workspace' AND owner_id = v_res.workspace_id
     FOR UPDATE;

  IF v_res.reserved_bytes > 0 THEN
    UPDATE public.usage_records
       SET reserved_bytes = greatest(0, reserved_bytes - v_res.reserved_bytes),
           updated_at = timezone('utc', now())
     WHERE owner_type = 'workspace' AND owner_id = v_res.workspace_id;
  END IF;

  PERFORM set_config('motif.from_reservation', 'on', true);

  IF v_res.replace_asset_id IS NULL THEN
    INSERT INTO public.assets (
      id, workspace_id, project_id, title, type, file_format,
      file_size_bytes, storage_path, status, created_by
    ) VALUES (
      v_res.asset_id, v_res.workspace_id, v_res.project_id,
      coalesce(NULLIF(trim(p_title), ''), 'Untitled Asset'),
      p_type,
      coalesce(NULLIF(trim(p_file_format), ''), 'bin'),
      v_obj_size, v_res.storage_path, coalesce(p_status, 'draft'), v_res.created_by
    )
    RETURNING id INTO v_final_id;
  ELSE
    UPDATE public.assets
       SET title           = coalesce(NULLIF(trim(p_title), ''), title),
           file_format     = coalesce(NULLIF(trim(p_file_format), ''), file_format),
           file_size_bytes = v_obj_size,
           storage_path    = v_res.storage_path,
           updated_at      = timezone('utc', now())
     WHERE id = v_res.replace_asset_id
       AND workspace_id = v_res.workspace_id
       AND deleted_at IS NULL
    RETURNING id INTO v_final_id;

    IF v_final_id IS NULL THEN
      RAISE EXCEPTION 'Target asset no longer active' USING ERRCODE = 'check_violation';
    END IF;

    IF v_res.old_storage_path IS NOT NULL AND v_res.old_storage_path <> v_res.storage_path THEN
      INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
      VALUES (
        'storage_delete_object',
        'storage_delete:studio-assets:' || v_res.old_storage_path,
        jsonb_build_object('bucket', 'studio-assets', 'path', v_res.old_storage_path)
      )
      ON CONFLICT (dedupe_key) DO NOTHING;
    END IF;
  END IF;

  UPDATE public.storage_upload_reservations
     SET status = 'committed',
         committed_at = timezone('utc', now())
   WHERE id = v_res.id;

  RETURN v_final_id;
END $$;

CREATE OR REPLACE FUNCTION public.release_asset_upload(p_reservation_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_res  public.storage_upload_reservations%ROWTYPE;
  v_role text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_res
    FROM public.storage_upload_reservations
   WHERE id = p_reservation_id
     FOR UPDATE;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  v_role := private.get_workspace_role(v_res.workspace_id);
  IF v_res.created_by <> v_uid AND coalesce(v_role, '') NOT IN ('owner','admin') THEN
    RAISE EXCEPTION 'Not authorized to release this reservation' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF v_res.status IN ('released', 'expired') THEN
    RETURN false;
  END IF;
  IF v_res.status = 'committed' THEN
    RAISE EXCEPTION 'Cannot release a committed upload reservation' USING ERRCODE = 'check_violation';
  END IF;

  IF v_res.reserved_bytes > 0 THEN
    UPDATE public.usage_records
       SET reserved_bytes = greatest(0, reserved_bytes - v_res.reserved_bytes),
           updated_at = timezone('utc', now())
     WHERE owner_type = 'workspace' AND owner_id = v_res.workspace_id;
  END IF;

  UPDATE public.storage_upload_reservations
     SET status = 'released',
         released_at = timezone('utc', now())
   WHERE id = v_res.id;

  INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload, next_run_at)
  VALUES (
    'storage_delete_object',
    'storage_delete:studio-assets:' || v_res.storage_path,
    jsonb_build_object('bucket', 'studio-assets', 'path', v_res.storage_path),
    greatest(timezone('utc', now()), v_res.expires_at)
  )
  ON CONFLICT (dedupe_key) DO NOTHING;

  RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.reserve_asset_upload(uuid, uuid, bigint, text, text, uuid),
  public.commit_asset_upload(uuid, text, text, text, text),
  public.release_asset_upload(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reserve_asset_upload(uuid, uuid, bigint, text, text, uuid),
  public.commit_asset_upload(uuid, text, text, text, text),
  public.release_asset_upload(uuid) TO authenticated;

-- ---------------------------------------------------------------------
-- 16.3 Tighten studio-assets storage policies & hard-delete cleanup
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS "studio_assets_insert" ON storage.objects;
CREATE POLICY "studio_assets_insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'studio-assets'
    AND (storage.foldername(name))[2] = 'projects'
    AND EXISTS (
      SELECT 1 FROM public.storage_upload_reservations r
       WHERE r.storage_path = name
         AND r.workspace_id = private.safe_uuid((storage.foldername(name))[1])
         AND r.project_id   = private.safe_uuid((storage.foldername(name))[3])
         AND r.created_by   = (SELECT auth.uid())
         AND r.status       = 'reserved'
         AND r.expires_at   > timezone('utc', now())
    )
  );

DROP POLICY IF EXISTS "studio_assets_update" ON storage.objects;
CREATE POLICY "studio_assets_update" ON storage.objects FOR UPDATE TO authenticated
  USING (false)
  WITH CHECK (false);

CREATE OR REPLACE FUNCTION private.on_asset_hard_delete()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF OLD.storage_path IS NOT NULL THEN
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
    VALUES (
      'storage_delete_object',
      'storage_delete:studio-assets:' || OLD.storage_path,
      jsonb_build_object('bucket', 'studio-assets', 'path', OLD.storage_path)
    )
    ON CONFLICT (dedupe_key) DO NOTHING;
  END IF;
  RETURN OLD;
END $$;

CREATE TRIGGER assets_after_delete_cleanup AFTER DELETE ON public.assets
  FOR EACH ROW EXECUTE FUNCTION private.on_asset_hard_delete();

-- Schedule periodic reservation expiry every 5 minutes
SELECT cron.schedule('motif-expire-storage-reservations', '*/5 * * * *', $$SELECT private.expire_storage_reservations(NULL);$$);

-- ---------------------------------------------------------------------
-- 16.4 Deliverable assets, staff-only internal notes & reviewer download auth
-- ---------------------------------------------------------------------
CREATE TABLE public.deliverable_staff_notes (
  deliverable_id UUID PRIMARY KEY,
  workspace_id   UUID NOT NULL,
  notes          TEXT NOT NULL DEFAULT '',
  updated_by     UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  CONSTRAINT deliverable_staff_notes_tenant_fk FOREIGN KEY (deliverable_id, workspace_id)
    REFERENCES public.deliverables(id, workspace_id) ON DELETE CASCADE
);

ALTER TABLE public.deliverable_staff_notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deliverable_staff_notes FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.deliverable_staff_notes FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.deliverable_staff_notes TO authenticated;
GRANT ALL ON public.deliverable_staff_notes TO service_role;

CREATE POLICY deliverable_staff_notes_staff ON public.deliverable_staff_notes
  FOR ALL TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

CREATE TABLE public.deliverable_assets (
  deliverable_id UUID NOT NULL,
  asset_id       UUID NOT NULL,
  workspace_id   UUID NOT NULL,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  PRIMARY KEY (deliverable_id, asset_id),
  CONSTRAINT deliverable_assets_deliv_fk FOREIGN KEY (deliverable_id, workspace_id)
    REFERENCES public.deliverables(id, workspace_id) ON DELETE CASCADE,
  CONSTRAINT deliverable_assets_asset_fk FOREIGN KEY (asset_id, workspace_id)
    REFERENCES public.assets(id, workspace_id) ON DELETE CASCADE
);

ALTER TABLE public.deliverable_assets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deliverable_assets FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.deliverable_assets FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.deliverable_assets TO authenticated;
GRANT ALL ON public.deliverable_assets TO service_role;

CREATE POLICY deliverable_assets_select ON public.deliverable_assets
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.deliverables d
      JOIN public.assets a ON a.id = asset_id
      LEFT JOIN public.projects p ON p.id = a.project_id
      WHERE d.id = deliverable_id
        AND d.deleted_at IS NULL
        AND a.deleted_at IS NULL
        AND (p.id IS NULL OR p.deleted_at IS NULL)
        AND (
          d.workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
          OR a.project_id IN (SELECT private.my_assigned_project_ids())
          OR (d.status = 'In Review' AND (d.workspace_id, d.client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))
        )
    )
  );

CREATE POLICY deliverable_assets_insert_staff ON public.deliverable_assets
  FOR INSERT TO authenticated
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

CREATE POLICY deliverable_assets_delete_staff ON public.deliverable_assets
  FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

CREATE OR REPLACE FUNCTION public.authorize_reviewer_asset_download(
  p_deliverable_id UUID,
  p_asset_id       UUID
)
RETURNS TABLE (
  storage_path    TEXT,
  title           TEXT,
  file_format     TEXT,
  file_size_bytes BIGINT
) LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_del  public.deliverables%ROWTYPE;
  v_ast  public.assets%ROWTYPE;
  v_pdel timestamptz;
  v_role text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT d.* INTO v_del
    FROM public.deliverables d
    JOIN public.deliverable_assets da ON da.deliverable_id = d.id AND da.workspace_id = d.workspace_id
   WHERE d.id = p_deliverable_id
     AND da.asset_id = p_asset_id
     AND d.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Deliverable asset not found' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT a.* INTO v_ast
    FROM public.assets a
   WHERE a.id = p_asset_id
     AND a.workspace_id = v_del.workspace_id
     AND a.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Asset not found or deleted' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT deleted_at INTO v_pdel FROM public.projects WHERE id = v_ast.project_id;
  IF v_pdel IS NOT NULL THEN
    RAISE EXCEPTION 'Project is deleted' USING ERRCODE = 'insufficient_privilege';
  END IF;

  v_role := private.get_workspace_role(v_del.workspace_id);

  IF v_role IN ('owner','admin','member') THEN
    RETURN QUERY SELECT v_ast.storage_path, v_ast.title, v_ast.file_format, v_ast.file_size_bytes;
    RETURN;
  END IF;

  IF v_role = 'collaborator' AND private.collab_can_access_project(v_del.workspace_id, v_ast.project_id) THEN
    RETURN QUERY SELECT v_ast.storage_path, v_ast.title, v_ast.file_format, v_ast.file_size_bytes;
    RETURN;
  END IF;

  IF v_role = 'client_reviewer'
     AND v_del.status = 'In Review'
     AND EXISTS (
       SELECT 1 FROM private.my_reviewer_scope() s
        WHERE s.workspace_id = v_del.workspace_id AND s.client_id = v_del.client_id
     ) THEN
    RETURN QUERY SELECT v_ast.storage_path, v_ast.title, v_ast.file_format, v_ast.file_size_bytes;
    RETURN;
  END IF;

  RAISE EXCEPTION 'Not authorized to download this deliverable asset' USING ERRCODE = 'insufficient_privilege';
END $$;

REVOKE ALL ON FUNCTION public.authorize_reviewer_asset_download(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.authorize_reviewer_asset_download(uuid, uuid) TO authenticated;
