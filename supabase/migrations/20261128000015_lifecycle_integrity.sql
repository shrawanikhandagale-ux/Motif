-- =====================================================================
-- MOTIF v2.1 :: 15 Batch 2 Lifecycle & Account Integrity
-- Implements:
--   1. Durable external_cleanup_jobs outbox + claim/complete/retry RPCs
--   2. Account deletion lifecycle (personal WS cleanup, listing unpublishing,
--      studio survival, inquiry PII anonymization, immutable log decoupling)
--   3. Transactional studio ownership transfer + immutable transfer audit log
--   4. Coordinated parent-child soft deletion & operation-scoped restoration
-- =====================================================================

-- ---------------------------------------------------------------------
-- 15.1 Durable external cleanup outbox (Stripe cancellations, Storage deletes)
-- ---------------------------------------------------------------------
CREATE TABLE public.external_cleanup_jobs (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  job_type     TEXT NOT NULL CHECK (job_type IN ('stripe_cancel_subscription', 'storage_delete_object', 'storage_delete_prefix')),
  dedupe_key   TEXT NOT NULL UNIQUE,
  payload      JSONB NOT NULL,
  status       TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'processing', 'completed', 'failed')),
  attempts     INT NOT NULL DEFAULT 0,
  max_attempts INT NOT NULL DEFAULT 5,
  next_run_at  TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  locked_at    TIMESTAMPTZ,
  last_error   TEXT,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  completed_at TIMESTAMPTZ
);

CREATE INDEX external_cleanup_jobs_runnable_idx
  ON public.external_cleanup_jobs (next_run_at)
  WHERE status = 'pending';
CREATE INDEX external_cleanup_jobs_stale_idx
  ON public.external_cleanup_jobs (locked_at)
  WHERE status = 'processing';

ALTER TABLE public.external_cleanup_jobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.external_cleanup_jobs FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.external_cleanup_jobs FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.external_cleanup_jobs TO service_role;

CREATE OR REPLACE FUNCTION public.claim_external_cleanup_jobs(p_batch INT DEFAULT 10)
RETURNS SETOF public.external_cleanup_jobs
LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.external_cleanup_jobs j
     SET status = 'processing',
         locked_at = timezone('utc', now())
   WHERE j.id IN (
     SELECT id FROM public.external_cleanup_jobs
      WHERE (status = 'pending' AND next_run_at <= timezone('utc', now()))
         OR (status = 'processing' AND locked_at < timezone('utc', now()) - interval '10 minutes')
      ORDER BY next_run_at
      LIMIT p_batch
      FOR UPDATE SKIP LOCKED
   )
  RETURNING j.*;
$$;

CREATE OR REPLACE FUNCTION public.complete_external_cleanup_job(
  p_job_id  UUID,
  p_success BOOLEAN,
  p_error   TEXT DEFAULT NULL
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_job public.external_cleanup_jobs;
  v_next_attempts int;
BEGIN
  SELECT * INTO v_job FROM public.external_cleanup_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;

  IF p_success THEN
    UPDATE public.external_cleanup_jobs
       SET status = 'completed',
           completed_at = timezone('utc', now()),
           locked_at = NULL,
           last_error = NULL
     WHERE id = v_job.id;
  ELSE
    v_next_attempts := v_job.attempts + 1;
    IF v_next_attempts >= v_job.max_attempts THEN
      UPDATE public.external_cleanup_jobs
         SET status = 'failed',
             attempts = v_next_attempts,
             locked_at = NULL,
             last_error = left(coalesce(p_error, 'Unknown error'), 1000)
       WHERE id = v_job.id;
    ELSE
      UPDATE public.external_cleanup_jobs
         SET status = 'pending',
             attempts = v_next_attempts,
             locked_at = NULL,
             last_error = left(coalesce(p_error, 'Unknown error'), 1000),
             next_run_at = timezone('utc', now()) + (interval '1 minute' * power(2, v_next_attempts - 1))
       WHERE id = v_job.id;
    END IF;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.retry_failed_cleanup_job(p_job_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  UPDATE public.external_cleanup_jobs
     SET status = 'pending',
         attempts = 0,
         next_run_at = timezone('utc', now()),
         locked_at = NULL
   WHERE id = p_job_id AND status = 'failed';
  RETURN FOUND;
END $$;

REVOKE ALL ON FUNCTION public.claim_external_cleanup_jobs(int),
  public.complete_external_cleanup_job(uuid, boolean, text),
  public.retry_failed_cleanup_job(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_external_cleanup_jobs(int),
  public.complete_external_cleanup_job(uuid, boolean, text),
  public.retry_failed_cleanup_job(uuid) TO service_role;

-- ---------------------------------------------------------------------
-- 15.2 Account deletion & FK lifecycle adjustments
-- ---------------------------------------------------------------------
-- Decouple immutable historical logs from profiles/workspaces FKs so deleting a profile
-- or workspace never trips activity_immutable or ON DELETE RESTRICT.
ALTER TABLE public.activity_feed    DROP CONSTRAINT IF EXISTS activity_feed_actor_id_fkey;
ALTER TABLE public.activity_feed    DROP CONSTRAINT IF EXISTS activity_feed_workspace_id_fkey;
ALTER TABLE public.admin_audit_logs DROP CONSTRAINT IF EXISTS admin_audit_logs_admin_id_fkey;

-- Studio-owned marketplace listings survive member/seller departure (seller_id -> NULL);
-- personal-workspace listings are unpublished & removed with the personal workspace.
ALTER TABLE public.marketplace_listings ALTER COLUMN seller_id DROP NOT NULL;
ALTER TABLE public.marketplace_listings DROP CONSTRAINT IF EXISTS marketplace_listings_seller_id_fkey;
ALTER TABLE public.marketplace_listings
  ADD CONSTRAINT marketplace_listings_seller_id_fkey
  FOREIGN KEY (seller_id) REFERENCES public.profiles(id) ON DELETE SET NULL;

-- Preserve listing_guard on INSERT/explicit seller change, while permitting FK ON DELETE SET NULL
CREATE OR REPLACE FUNCTION private.listing_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.seller_id IS NULL THEN
    IF TG_OP = 'INSERT' THEN
      RAISE EXCEPTION 'seller_id is required on listing creation' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW; -- allows FK ON DELETE SET NULL when seller departs a continuing studio
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = NEW.workspace_id
                 AND user_id = NEW.seller_id AND role IN ('owner','admin','member')) THEN
    RAISE EXCEPTION 'seller_id must be a staff member of the workspace' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

-- Replace on_profile_delete():
--   1. Refuse if sole owner of any studio workspace
--   2. Anonymize buyer PII on marketplace_inquiries
--   3. Unpublish personal-workspace listings
--   4. Enqueue idempotent Stripe & Storage external cleanup jobs
--   5. Delete personal workspace (cascading personal projects/clients/assets/listings)
CREATE OR REPLACE FUNCTION private.on_profile_delete()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_personal_ws uuid;
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.workspace_members m
    JOIN public.workspaces w ON w.id = m.workspace_id
    WHERE m.user_id = OLD.id AND m.role = 'owner' AND w.type = 'studio'
      AND NOT EXISTS (SELECT 1 FROM public.workspace_members o
                      WHERE o.workspace_id = m.workspace_id AND o.role = 'owner' AND o.user_id <> OLD.id)
  ) THEN
    RAISE EXCEPTION 'Transfer or delete the studio workspaces you solely own before deleting this account'
      USING ERRCODE = 'restrict_violation';
  END IF;

  SELECT id INTO v_personal_ws
    FROM public.workspaces
   WHERE type = 'personal' AND created_by = OLD.id;

  -- Anonymize buyer email on historical inquiries while preserving inquiry records
  UPDATE public.marketplace_inquiries
     SET buyer_email = 'deleted-' || substr(replace(OLD.id::text, '-', ''), 1, 12) || '@anonymized.motif.invalid'
   WHERE buyer_user_id = OLD.id;

  -- Enqueue Stripe cancellation for user-owned live subscriptions
  INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
  SELECT 'stripe_cancel_subscription',
         'stripe_cancel:sub:' || s.provider_subscription_id,
         jsonb_build_object('provider_subscription_id', s.provider_subscription_id, 'owner_type', 'user', 'owner_id', OLD.id)
    FROM public.subscriptions s
   WHERE s.owner_type = 'user' AND s.owner_id = OLD.id
     AND s.status IN ('active', 'trialing', 'past_due')
  ON CONFLICT (dedupe_key) DO NOTHING;

  -- Enqueue avatar prefix cleanup
  INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
  VALUES ('storage_delete_prefix', 'storage_delete:avatars:' || OLD.id::text,
          jsonb_build_object('bucket', 'avatars', 'prefix', OLD.id::text || '/'))
  ON CONFLICT (dedupe_key) DO NOTHING;

  IF v_personal_ws IS NOT NULL THEN
    -- Explicitly unpublish personal marketplace listings before personal workspace cascade
    UPDATE public.marketplace_listings
       SET is_published = false
     WHERE workspace_id = v_personal_ws AND is_published = true;

    -- Enqueue storage object deletions for personal assets
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
    SELECT 'storage_delete_object',
           'storage_delete:studio-assets:' || a.storage_path,
           jsonb_build_object('bucket', 'studio-assets', 'path', a.storage_path)
      FROM public.assets a
     WHERE a.workspace_id = v_personal_ws
    ON CONFLICT (dedupe_key) DO NOTHING;

    PERFORM set_config('motif.allow_personal_delete', 'on', true);
    DELETE FROM public.workspaces WHERE id = v_personal_ws;
  END IF;

  RETURN OLD;
END $$;

-- Enqueue external Stripe + Storage cleanup when a studio workspace is deleted
CREATE OR REPLACE FUNCTION private.on_studio_workspace_delete()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF OLD.type = 'studio' THEN
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
    SELECT 'stripe_cancel_subscription',
           'stripe_cancel:sub:' || s.provider_subscription_id,
           jsonb_build_object('provider_subscription_id', s.provider_subscription_id, 'owner_type', 'workspace', 'owner_id', OLD.id)
      FROM public.subscriptions s
     WHERE s.owner_type = 'workspace' AND s.owner_id = OLD.id
       AND s.status IN ('active', 'trialing', 'past_due')
    ON CONFLICT (dedupe_key) DO NOTHING;

    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload)
    SELECT 'storage_delete_object',
           'storage_delete:studio-assets:' || a.storage_path,
           jsonb_build_object('bucket', 'studio-assets', 'path', a.storage_path)
      FROM public.assets a
     WHERE a.workspace_id = OLD.id
    ON CONFLICT (dedupe_key) DO NOTHING;
  END IF;
  RETURN OLD;
END $$;

CREATE TRIGGER workspaces_before_delete_cleanup BEFORE DELETE ON public.workspaces
  FOR EACH ROW EXECUTE FUNCTION private.on_studio_workspace_delete();

-- ---------------------------------------------------------------------
-- 15.3 Studio ownership transfer + immutable audit log
-- ---------------------------------------------------------------------
CREATE TABLE public.workspace_ownership_transfers (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id   UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  from_user_id   UUID NOT NULL,
  to_user_id     UUID NOT NULL,
  transferred_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);
ALTER TABLE public.workspace_ownership_transfers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.workspace_ownership_transfers FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.workspace_ownership_transfers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.workspace_ownership_transfers TO authenticated;
GRANT ALL ON public.workspace_ownership_transfers TO service_role;

CREATE POLICY ownership_transfers_select ON public.workspace_ownership_transfers
  FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE TRIGGER ownership_transfers_immutable BEFORE UPDATE OR DELETE ON public.workspace_ownership_transfers
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();

-- Enforce single-owner invariant during normal member_before_write, allowing atomic swap via GUC
CREATE OR REPLACE FUNCTION private.member_before_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_type text; v_cap bigint; v_seats int;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.workspace_id <> OLD.workspace_id OR NEW.user_id <> OLD.user_id
                           OR NEW.client_id IS DISTINCT FROM OLD.client_id) THEN
    RAISE EXCEPTION 'Only the role of a membership can change' USING ERRCODE = 'integrity_constraint_violation';
  END IF;

  SELECT type INTO v_type FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;

  IF v_type = 'personal' THEN
    IF TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = NEW.workspace_id) THEN
      RAISE EXCEPTION 'Personal workspaces are locked to 1 member' USING ERRCODE = 'check_violation';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.role <> 'owner' THEN
      RAISE EXCEPTION 'Personal workspace owner cannot change' USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  -- Prevent creating a second owner outside transfer_workspace_ownership()
  IF NEW.role = 'owner'
     AND coalesce(current_setting('motif.allow_owner_swap', true), '') <> 'on'
     AND EXISTS (SELECT 1 FROM public.workspace_members
                 WHERE workspace_id = NEW.workspace_id AND role = 'owner'
                   AND (TG_OP = 'INSERT' OR id <> OLD.id)) THEN
    RAISE EXCEPTION 'A workspace can have only one owner; use transfer_workspace_ownership()'
      USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.role IN ('owner','admin','member') AND (TG_OP = 'INSERT' OR OLD.role NOT IN ('owner','admin','member')) THEN
    v_cap := private.entitlement(NEW.workspace_id, 'max_seats');
    IF v_cap <> -1 THEN
      SELECT count(*) INTO v_seats FROM public.workspace_members
      WHERE workspace_id = NEW.workspace_id AND role IN ('owner','admin','member');
      IF v_seats >= v_cap THEN
        RAISE EXCEPTION 'Seat limit reached for this plan (% seats)', v_cap USING ERRCODE = 'check_violation';
      END IF;
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.role = 'owner' AND NEW.role <> 'owner'
     AND NOT EXISTS (SELECT 1 FROM public.workspace_members
                     WHERE workspace_id = OLD.workspace_id AND role = 'owner' AND id <> OLD.id) THEN
    RAISE EXCEPTION 'A workspace must keep at least one owner' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.transfer_workspace_ownership(
  p_workspace_id UUID,
  p_new_owner_id UUID
)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid        uuid := (SELECT auth.uid());
  v_ws_type    text;
  v_caller_role text;
  v_target_role text;
  v_owner_cnt  int;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Lock workspace row to serialize concurrent ownership transfers
  SELECT type INTO v_ws_type FROM public.workspaces WHERE id = p_workspace_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Workspace not found' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_ws_type <> 'studio' THEN
    RAISE EXCEPTION 'Personal workspaces cannot be transferred' USING ERRCODE = 'check_violation';
  END IF;

  SELECT role INTO v_caller_role
    FROM public.workspace_members
   WHERE workspace_id = p_workspace_id AND user_id = v_uid;
  IF v_caller_role IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'Only the workspace owner can transfer ownership' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_new_owner_id IS NULL OR p_new_owner_id = v_uid THEN
    RAISE EXCEPTION 'Target new owner must be a different member' USING ERRCODE = 'check_violation';
  END IF;

  SELECT role INTO v_target_role
    FROM public.workspace_members
   WHERE workspace_id = p_workspace_id AND user_id = p_new_owner_id;
  IF v_target_role IS NULL OR v_target_role NOT IN ('admin', 'member') THEN
    RAISE EXCEPTION 'Target user must be an active admin or member of this studio' USING ERRCODE = 'check_violation';
  END IF;

  PERFORM set_config('motif.allow_owner_swap', 'on', true);

  UPDATE public.workspace_members
     SET role = 'owner'
   WHERE workspace_id = p_workspace_id AND user_id = p_new_owner_id;

  UPDATE public.workspace_members
     SET role = 'admin'
   WHERE workspace_id = p_workspace_id AND user_id = v_uid;

  SELECT count(*) INTO v_owner_cnt
    FROM public.workspace_members
   WHERE workspace_id = p_workspace_id AND role = 'owner';
  IF v_owner_cnt <> 1 THEN
    RAISE EXCEPTION 'Ownership invariant violated (% owners)', v_owner_cnt;
  END IF;

  INSERT INTO public.workspace_ownership_transfers (workspace_id, from_user_id, to_user_id)
  VALUES (p_workspace_id, v_uid, p_new_owner_id);

  INSERT INTO public.activity_feed (workspace_id, actor_id, entity_type, entity_id, verb, summary)
  VALUES (p_workspace_id, v_uid, 'workspace', p_workspace_id, 'updated', 'Studio ownership transferred');
END $$;

REVOKE ALL ON FUNCTION public.transfer_workspace_ownership(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.transfer_workspace_ownership(uuid, uuid) TO authenticated;

-- ---------------------------------------------------------------------
-- 15.4 Coordinated parent-child soft deletion & operation-scoped restoration
-- ---------------------------------------------------------------------
CREATE TABLE public.soft_delete_operations (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  root_table   TEXT NOT NULL CHECK (root_table IN ('projects', 'assets', 'clients', 'campaigns', 'deliverables')),
  root_id      UUID NOT NULL,
  actor_id     UUID,
  deleted_at   TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  restored_at  TIMESTAMPTZ
);
ALTER TABLE public.soft_delete_operations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.soft_delete_operations FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.soft_delete_operations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.soft_delete_operations TO authenticated;
GRANT ALL ON public.soft_delete_operations TO service_role;

CREATE POLICY soft_delete_ops_select ON public.soft_delete_operations
  FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

ALTER TABLE public.projects     ADD COLUMN IF NOT EXISTS deleted_by_op_id UUID REFERENCES public.soft_delete_operations(id) ON DELETE SET NULL;
ALTER TABLE public.assets       ADD COLUMN IF NOT EXISTS deleted_by_op_id UUID REFERENCES public.soft_delete_operations(id) ON DELETE SET NULL;
ALTER TABLE public.clients      ADD COLUMN IF NOT EXISTS deleted_by_op_id UUID REFERENCES public.soft_delete_operations(id) ON DELETE SET NULL;
ALTER TABLE public.campaigns    ADD COLUMN IF NOT EXISTS deleted_by_op_id UUID REFERENCES public.soft_delete_operations(id) ON DELETE SET NULL;
ALTER TABLE public.deliverables ADD COLUMN IF NOT EXISTS deleted_by_op_id UUID REFERENCES public.soft_delete_operations(id) ON DELETE SET NULL;

CREATE INDEX projects_del_op_idx     ON public.projects (deleted_by_op_id)     WHERE deleted_by_op_id IS NOT NULL;
CREATE INDEX assets_del_op_idx       ON public.assets (deleted_by_op_id)       WHERE deleted_by_op_id IS NOT NULL;
CREATE INDEX deliverables_del_op_idx ON public.deliverables (deleted_by_op_id) WHERE deleted_by_op_id IS NOT NULL;

DROP FUNCTION IF EXISTS public.soft_delete(text, uuid);
CREATE OR REPLACE FUNCTION public.soft_delete(p_table TEXT, p_id UUID)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid      uuid := (SELECT auth.uid());
  v_ws       uuid;
  v_del_at   timestamptz;
  v_existing_op uuid;
  v_op_id    uuid;
  v_now      timestamptz := timezone('utc', now());
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_table NOT IN ('projects','assets','clients','campaigns','deliverables') THEN
    RAISE EXCEPTION 'soft_delete not supported for %', p_table;
  END IF;

  EXECUTE format('SELECT workspace_id, deleted_at, deleted_by_op_id FROM public.%I WHERE id = $1 FOR UPDATE', p_table)
    INTO v_ws, v_del_at, v_existing_op USING p_id;

  IF v_ws IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.workspace_members
     WHERE workspace_id = v_ws AND user_id = v_uid AND role IN ('owner','admin')
  ) THEN
    RAISE EXCEPTION 'Not found or not permitted' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Idempotent: if already soft-deleted, return its existing op_id without mutating children
  IF v_del_at IS NOT NULL THEN
    RETURN v_existing_op;
  END IF;

  -- Lock workspace to serialize concurrent parent/child delete/restore operations
  PERFORM 1 FROM public.workspaces WHERE id = v_ws FOR UPDATE;

  INSERT INTO public.soft_delete_operations (workspace_id, root_table, root_id, actor_id, deleted_at)
  VALUES (v_ws, p_table, p_id, v_uid, v_now)
  RETURNING id INTO v_op_id;

  EXECUTE format('UPDATE public.%I SET deleted_at = $1, deleted_by_op_id = $2 WHERE id = $3', p_table)
    USING v_now, v_op_id, p_id;

  -- Cascade only to active (deleted_at IS NULL) children so independently deleted children stay distinct
  IF p_table = 'projects' THEN
    UPDATE public.assets
       SET deleted_at = v_now, deleted_by_op_id = v_op_id
     WHERE workspace_id = v_ws AND project_id = p_id AND deleted_at IS NULL;

    UPDATE public.deliverables
       SET deleted_at = v_now, deleted_by_op_id = v_op_id
     WHERE workspace_id = v_ws AND project_id = p_id AND deleted_at IS NULL;
  ELSIF p_table = 'clients' THEN
    UPDATE public.deliverables
       SET deleted_at = v_now, deleted_by_op_id = v_op_id
     WHERE workspace_id = v_ws AND client_id = p_id AND deleted_at IS NULL;
  END IF;

  RETURN v_op_id;
END $$;

CREATE OR REPLACE FUNCTION public.restore_soft_deleted(p_table TEXT, p_id UUID)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_ws    uuid;
  v_del   timestamptz;
  v_op_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_table NOT IN ('projects','assets','clients','campaigns','deliverables') THEN
    RAISE EXCEPTION 'restore_soft_deleted not supported for %', p_table;
  END IF;

  EXECUTE format('SELECT workspace_id, deleted_at, deleted_by_op_id FROM public.%I WHERE id = $1 FOR UPDATE', p_table)
    INTO v_ws, v_del, v_op_id USING p_id;

  IF v_ws IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.workspace_members
     WHERE workspace_id = v_ws AND user_id = v_uid AND role IN ('owner','admin')
  ) THEN
    RAISE EXCEPTION 'Not found or not permitted' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Idempotent: already active
  IF v_del IS NULL THEN
    RETURN false;
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = v_ws FOR UPDATE;

  -- If restoring a child whose parent is still soft-deleted, block inconsistent restoration
  IF p_table = 'assets' AND EXISTS (
    SELECT 1 FROM public.assets a JOIN public.projects p ON p.id = a.project_id
     WHERE a.id = p_id AND p.deleted_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Restore parent project before restoring this asset' USING ERRCODE = 'check_violation';
  END IF;
  IF p_table = 'deliverables' AND EXISTS (
    SELECT 1 FROM public.deliverables d JOIN public.clients c ON c.id = d.client_id
     WHERE d.id = p_id AND c.deleted_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Restore parent client before restoring this deliverable' USING ERRCODE = 'check_violation';
  END IF;

  EXECUTE format('UPDATE public.%I SET deleted_at = NULL, deleted_by_op_id = NULL WHERE id = $1', p_table)
    USING p_id;

  -- Restore ONLY children that were soft-deleted by this exact operation
  IF v_op_id IS NOT NULL THEN
    IF p_table = 'projects' THEN
      UPDATE public.assets
         SET deleted_at = NULL, deleted_by_op_id = NULL
       WHERE workspace_id = v_ws AND project_id = p_id AND deleted_by_op_id = v_op_id AND deleted_at IS NOT NULL;

      UPDATE public.deliverables
         SET deleted_at = NULL, deleted_by_op_id = NULL
       WHERE workspace_id = v_ws AND project_id = p_id AND deleted_by_op_id = v_op_id AND deleted_at IS NOT NULL;
    ELSIF p_table = 'clients' THEN
      UPDATE public.deliverables
         SET deleted_at = NULL, deleted_by_op_id = NULL
       WHERE workspace_id = v_ws AND client_id = p_id AND deleted_by_op_id = v_op_id AND deleted_at IS NOT NULL;
    END IF;

    UPDATE public.soft_delete_operations
       SET restored_at = timezone('utc', now())
     WHERE id = v_op_id;
  END IF;

  RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.soft_delete(text, uuid), public.restore_soft_deleted(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.soft_delete(text, uuid), public.restore_soft_deleted(text, uuid) TO authenticated;

-- Ensure deleted parents cannot leak child rows or storage objects via RLS
DROP POLICY IF EXISTS checklist_select ON public.project_checklist_items;
CREATE POLICY checklist_select ON public.project_checklist_items FOR SELECT TO authenticated
  USING (
    EXISTS (SELECT 1 FROM public.projects p WHERE p.id = project_id AND p.deleted_at IS NULL)
    AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
         OR project_id IN (SELECT private.my_assigned_project_ids()))
  );

DROP POLICY IF EXISTS handoffs_select ON public.asset_handoffs;
CREATE POLICY handoffs_select ON public.asset_handoffs FOR SELECT TO authenticated
  USING (
    EXISTS (SELECT 1 FROM public.assets a WHERE a.id = asset_id AND a.deleted_at IS NULL)
    AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
  );

DROP POLICY IF EXISTS "studio_assets_select" ON storage.objects;
CREATE POLICY "studio_assets_select" ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'studio-assets'
    AND (storage.foldername(name))[2] = 'projects'
    AND EXISTS (
      SELECT 1 FROM public.projects p
       WHERE p.id = private.safe_uuid((storage.foldername(name))[3])
         AND p.workspace_id = private.safe_uuid((storage.foldername(name))[1])
         AND p.deleted_at IS NULL
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.assets a
       WHERE a.storage_path = name AND a.deleted_at IS NOT NULL
    )
    AND (
      (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin','member')
      OR (SELECT private.collab_can_access_project(private.safe_uuid((storage.foldername(name))[1]), private.safe_uuid((storage.foldername(name))[3])))
    )
  );
