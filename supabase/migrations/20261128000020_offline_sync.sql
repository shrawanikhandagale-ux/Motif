-- =====================================================================
-- MOTIF v2.1 :: 20 Offline Sync Idempotency & Optimistic Concurrency (Batch 7)
-- Supports approved offline-capable entities ONLY:
--   project, content_post, checklist_item, deliverable_staff_note
-- =====================================================================

-- Add updated_at to project_checklist_items for uniform optimistic concurrency checks
ALTER TABLE public.project_checklist_items
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now());

CREATE TRIGGER checklist_items_set_updated_at
  BEFORE UPDATE ON public.project_checklist_items
  FOR EACH ROW EXECUTE FUNCTION private.set_updated_at();

-- Idempotency receipt table for offline sync mutations
CREATE TABLE public.offline_sync_receipts (
  workspace_id    UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
  user_id         UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  idempotency_key TEXT NOT NULL,
  entity_type     TEXT NOT NULL CHECK (entity_type IN ('project', 'content_post', 'checklist_item', 'deliverable_staff_note')),
  entity_id       UUID NOT NULL,
  operation       TEXT NOT NULL CHECK (operation IN ('create', 'update')),
  response        JSONB NOT NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  PRIMARY KEY (workspace_id, user_id, idempotency_key)
);

CREATE INDEX offline_sync_receipts_created_idx
  ON public.offline_sync_receipts (created_at);

ALTER TABLE public.offline_sync_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.offline_sync_receipts FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.offline_sync_receipts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.offline_sync_receipts TO authenticated;
GRANT ALL ON public.offline_sync_receipts TO service_role;

CREATE POLICY offline_receipts_select_own ON public.offline_sync_receipts
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- Transactional offline sync RPC with reauthorization, quota/RLS parity,
-- idempotency deduplication, and optimistic concurrency conflict detection.
CREATE OR REPLACE FUNCTION public.sync_offline_mutation(
  p_workspace_id        UUID,
  p_idempotency_key     TEXT,
  p_entity_type         TEXT,
  p_operation           TEXT,
  p_entity_id           UUID,
  p_payload             JSONB,
  p_expected_updated_at TIMESTAMPTZ DEFAULT NULL,
  p_force_overwrite     BOOLEAN DEFAULT false
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid      uuid := (SELECT auth.uid());
  v_role     text;
  v_receipt  jsonb;
  v_eid      uuid := coalesce(p_entity_id, gen_random_uuid());
  v_proj     public.projects%ROWTYPE;
  v_post     public.content_posts%ROWTYPE;
  v_chk      public.project_checklist_items%ROWTYPE;
  v_note     public.deliverable_staff_notes%ROWTYPE;
  v_del_ws   uuid;
  v_del_at   timestamptz;
  v_pdel     timestamptz;
  v_res      jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_idempotency_key IS NULL OR char_length(trim(p_idempotency_key)) = 0 THEN
    RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = 'check_violation';
  END IF;

  IF p_entity_type NOT IN ('project', 'content_post', 'checklist_item', 'deliverable_staff_note') THEN
    RAISE EXCEPTION 'Entity type % is online-only', coalesce(p_entity_type, 'null') USING ERRCODE = 'check_violation';
  END IF;

  IF p_operation NOT IN ('create', 'update') THEN
    RAISE EXCEPTION 'Invalid operation %', coalesce(p_operation, 'null') USING ERRCODE = 'check_violation';
  END IF;

  -- Always reauthorize current workspace membership before reading receipts or mutating
  v_role := private.get_workspace_role(p_workspace_id);
  IF v_role IS NULL OR v_role NOT IN ('owner', 'admin', 'member', 'collaborator') THEN
    RAISE EXCEPTION 'Not authorized for workspace' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Idempotency deduplication
  SELECT response INTO v_receipt
    FROM public.offline_sync_receipts
   WHERE workspace_id = p_workspace_id
     AND user_id = v_uid
     AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN v_receipt;
  END IF;

  IF p_entity_type = 'project' THEN
    IF p_operation = 'create' THEN
      IF v_role NOT IN ('owner', 'admin', 'member') THEN
        RAISE EXCEPTION 'Collaborators cannot create projects' USING ERRCODE = 'insufficient_privilege';
      END IF;
      INSERT INTO public.projects (
        id, workspace_id, brief_id, title, client_name, summary, status, tags, created_by
      ) VALUES (
        v_eid,
        p_workspace_id,
        p_payload ->> 'brief_id',
        coalesce(NULLIF(trim(p_payload ->> 'title'), ''), 'Untitled Project'),
        coalesce(NULLIF(trim(p_payload ->> 'client_name'), ''), 'Independent Production'),
        p_payload ->> 'summary',
        coalesce(NULLIF(p_payload ->> 'status', ''), 'draft'),
        coalesce((SELECT array_agg(x) FROM jsonb_array_elements_text(p_payload -> 'tags') x), '{}'),
        v_uid
      )
      RETURNING * INTO v_proj;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_proj.id, 'updated_at', v_proj.updated_at, 'record', to_jsonb(v_proj));
    ELSE
      SELECT * INTO v_proj FROM public.projects WHERE id = v_eid AND workspace_id = p_workspace_id FOR UPDATE;
      IF NOT FOUND OR v_proj.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION 'Project not found or deleted' USING ERRCODE = 'no_data_found';
      END IF;
      IF v_role = 'collaborator' AND NOT private.collab_can_access_project(p_workspace_id, v_eid) THEN
        RAISE EXCEPTION 'Collaborator not assigned to this project' USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF NOT coalesce(p_force_overwrite, false) AND p_expected_updated_at IS NOT NULL AND v_proj.updated_at <> p_expected_updated_at THEN
        RETURN jsonb_build_object('status', 'conflict', 'entity_id', v_proj.id, 'server_updated_at', v_proj.updated_at, 'server_record', to_jsonb(v_proj));
      END IF;
      IF v_role = 'collaborator' THEN
        IF v_proj.status IN ('completed', 'archived') AND (p_payload ? 'status') AND (p_payload ->> 'status') IS DISTINCT FROM v_proj.status THEN
          RAISE EXCEPTION 'Collaborators cannot reopen completed or archived projects' USING ERRCODE = 'insufficient_privilege';
        END IF;
        IF (p_payload ? 'status') AND (p_payload ->> 'status') IN ('completed', 'archived') AND v_proj.status NOT IN ('completed', 'archived') THEN
          RAISE EXCEPTION 'Collaborators cannot complete or archive projects' USING ERRCODE = 'insufficient_privilege';
        END IF;
      END IF;
      UPDATE public.projects
         SET title   = coalesce(p_payload ->> 'title', title),
             summary = CASE WHEN p_payload ? 'summary' THEN p_payload ->> 'summary' ELSE summary END,
             status  = coalesce(p_payload ->> 'status', status),
             tags    = CASE WHEN p_payload ? 'tags'
                            THEN coalesce((SELECT array_agg(x) FROM jsonb_array_elements_text(p_payload -> 'tags') x), '{}')
                            ELSE tags END
       WHERE id = v_eid
      RETURNING * INTO v_proj;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_proj.id, 'updated_at', v_proj.updated_at, 'record', to_jsonb(v_proj));
    END IF;

  ELSIF p_entity_type = 'content_post' THEN
    IF v_role NOT IN ('owner', 'admin', 'member') THEN
      RAISE EXCEPTION 'Only workspace staff can sync content posts' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF p_operation = 'create' THEN
      INSERT INTO public.content_posts (
        id, workspace_id, campaign_id, title, caption, channel, scheduled_date, scheduled_time, status, created_by
      ) VALUES (
        v_eid,
        p_workspace_id,
        NULLIF(p_payload ->> 'campaign_id', '')::uuid,
        coalesce(NULLIF(trim(p_payload ->> 'title'), ''), 'Untitled Post'),
        p_payload ->> 'caption',
        coalesce(p_payload ->> 'channel', 'Instagram'),
        coalesce(NULLIF(p_payload ->> 'scheduled_date', '')::date, current_date),
        NULLIF(p_payload ->> 'scheduled_time', '')::time,
        coalesce(p_payload ->> 'status', 'idea'),
        v_uid
      )
      RETURNING * INTO v_post;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_post.id, 'updated_at', v_post.updated_at, 'record', to_jsonb(v_post));
    ELSE
      SELECT * INTO v_post FROM public.content_posts WHERE id = v_eid AND workspace_id = p_workspace_id FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Content post not found' USING ERRCODE = 'no_data_found';
      END IF;
      IF NOT coalesce(p_force_overwrite, false) AND p_expected_updated_at IS NOT NULL AND v_post.updated_at <> p_expected_updated_at THEN
        RETURN jsonb_build_object('status', 'conflict', 'entity_id', v_post.id, 'server_updated_at', v_post.updated_at, 'server_record', to_jsonb(v_post));
      END IF;
      UPDATE public.content_posts
         SET title          = coalesce(p_payload ->> 'title', title),
             caption        = CASE WHEN p_payload ? 'caption' THEN p_payload ->> 'caption' ELSE caption END,
             channel        = coalesce(p_payload ->> 'channel', channel),
             scheduled_date = coalesce(NULLIF(p_payload ->> 'scheduled_date', '')::date, scheduled_date),
             scheduled_time = CASE WHEN p_payload ? 'scheduled_time' THEN NULLIF(p_payload ->> 'scheduled_time', '')::time ELSE scheduled_time END,
             status         = coalesce(p_payload ->> 'status', status)
       WHERE id = v_eid
      RETURNING * INTO v_post;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_post.id, 'updated_at', v_post.updated_at, 'record', to_jsonb(v_post));
    END IF;

  ELSIF p_entity_type = 'checklist_item' THEN
    IF p_operation = 'create' THEN
      IF v_role NOT IN ('owner', 'admin', 'member') THEN
        RAISE EXCEPTION 'Collaborators cannot create checklist items' USING ERRCODE = 'insufficient_privilege';
      END IF;
      SELECT deleted_at INTO v_pdel FROM public.projects
       WHERE id = (p_payload ->> 'project_id')::uuid AND workspace_id = p_workspace_id;
      IF NOT FOUND OR v_pdel IS NOT NULL THEN
        RAISE EXCEPTION 'Parent project not found or deleted' USING ERRCODE = 'no_data_found';
      END IF;
      INSERT INTO public.project_checklist_items (
        id, workspace_id, project_id, title, is_completed, sort_order
      ) VALUES (
        v_eid,
        p_workspace_id,
        (p_payload ->> 'project_id')::uuid,
        coalesce(NULLIF(trim(p_payload ->> 'title'), ''), 'Checklist item'),
        coalesce((p_payload ->> 'is_completed')::boolean, false),
        coalesce((p_payload ->> 'sort_order')::int, 0)
      )
      RETURNING * INTO v_chk;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_chk.id, 'updated_at', v_chk.updated_at, 'record', to_jsonb(v_chk));
    ELSE
      SELECT * INTO v_chk FROM public.project_checklist_items WHERE id = v_eid AND workspace_id = p_workspace_id FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Checklist item not found' USING ERRCODE = 'no_data_found';
      END IF;
      SELECT deleted_at INTO v_pdel FROM public.projects WHERE id = v_chk.project_id;
      IF v_pdel IS NOT NULL THEN
        RAISE EXCEPTION 'Parent project is deleted' USING ERRCODE = 'no_data_found';
      END IF;
      IF v_role = 'collaborator' AND NOT private.collab_can_access_project(p_workspace_id, v_chk.project_id) THEN
        RAISE EXCEPTION 'Collaborator not assigned to this project' USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF v_role = 'collaborator' AND (p_payload ? 'title') AND (p_payload ->> 'title') IS DISTINCT FROM v_chk.title THEN
        RAISE EXCEPTION 'Collaborators may only toggle completion' USING ERRCODE = 'insufficient_privilege';
      END IF;
      IF NOT coalesce(p_force_overwrite, false) AND p_expected_updated_at IS NOT NULL AND v_chk.updated_at <> p_expected_updated_at THEN
        RETURN jsonb_build_object('status', 'conflict', 'entity_id', v_chk.id, 'server_updated_at', v_chk.updated_at, 'server_record', to_jsonb(v_chk));
      END IF;
      UPDATE public.project_checklist_items
         SET title        = CASE WHEN v_role IN ('owner','admin','member') AND p_payload ? 'title' THEN p_payload ->> 'title' ELSE title END,
             is_completed = coalesce((p_payload ->> 'is_completed')::boolean, is_completed)
       WHERE id = v_eid
      RETURNING * INTO v_chk;
      v_res := jsonb_build_object('status', 'synced', 'entity_id', v_chk.id, 'updated_at', v_chk.updated_at, 'record', to_jsonb(v_chk));
    END IF;

  ELSIF p_entity_type = 'deliverable_staff_note' THEN
    IF v_role NOT IN ('owner', 'admin', 'member') THEN
      RAISE EXCEPTION 'Only workspace staff can edit deliverable staff notes' USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT workspace_id, deleted_at INTO v_del_ws, v_del_at
      FROM public.deliverables WHERE id = v_eid AND workspace_id = p_workspace_id;
    IF NOT FOUND OR v_del_at IS NOT NULL THEN
      RAISE EXCEPTION 'Deliverable not found or deleted' USING ERRCODE = 'no_data_found';
    END IF;

    SELECT * INTO v_note FROM public.deliverable_staff_notes
     WHERE deliverable_id = v_eid AND workspace_id = p_workspace_id FOR UPDATE;
    IF FOUND AND NOT coalesce(p_force_overwrite, false) AND p_expected_updated_at IS NOT NULL AND v_note.updated_at <> p_expected_updated_at THEN
      RETURN jsonb_build_object('status', 'conflict', 'entity_id', v_eid, 'server_updated_at', v_note.updated_at, 'server_record', to_jsonb(v_note));
    END IF;

    INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
    VALUES (v_eid, p_workspace_id, coalesce(p_payload ->> 'notes', ''), v_uid)
    ON CONFLICT (deliverable_id) DO UPDATE
      SET notes = EXCLUDED.notes,
          updated_by = v_uid,
          updated_at = timezone('utc', now())
    RETURNING * INTO v_note;
    v_res := jsonb_build_object('status', 'synced', 'entity_id', v_note.deliverable_id, 'updated_at', v_note.updated_at, 'record', to_jsonb(v_note));
  END IF;

  INSERT INTO public.offline_sync_receipts (
    workspace_id, user_id, idempotency_key, entity_type, entity_id, operation, response
  ) VALUES (
    p_workspace_id, v_uid, p_idempotency_key, p_entity_type, v_eid, p_operation, v_res
  )
  ON CONFLICT (workspace_id, user_id, idempotency_key) DO NOTHING;

  RETURN v_res;
END $$;

REVOKE ALL ON FUNCTION public.sync_offline_mutation(uuid, text, text, text, uuid, jsonb, timestamptz, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sync_offline_mutation(uuid, text, text, text, uuid, jsonb, timestamptz, boolean) TO authenticated;
