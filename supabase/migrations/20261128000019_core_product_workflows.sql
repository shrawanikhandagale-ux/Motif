-- =====================================================================
-- MOTIF v2.1 :: 19 Core Product Workflows (Batch 6)
-- Covers: Projects & Archiving, Project Briefs & Checklists, Client Archival Quota,
--         Project Assignments, Content Planner Integrity, Deliverable Submissions & Review.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 19.1 Projects: support 'archived' status, quota exclusion & collaborator guard
-- ---------------------------------------------------------------------
ALTER TABLE public.projects
  DROP CONSTRAINT IF EXISTS projects_status_check;
ALTER TABLE public.projects
  ADD CONSTRAINT projects_status_check
  CHECK (status IN ('draft', 'in_progress', 'review', 'completed', 'archived'));

CREATE OR REPLACE FUNCTION private.project_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_cap    bigint;
  v_active int;
BEGIN
  IF NEW.deleted_at IS NOT NULL OR NEW.status IN ('completed', 'archived') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL AND OLD.status NOT IN ('completed', 'archived') THEN
    RETURN NEW;
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;
  v_cap := private.entitlement(NEW.workspace_id, 'max_active_projects');
  IF v_cap <> -1 THEN
    SELECT count(*) INTO v_active
      FROM public.projects
     WHERE workspace_id = NEW.workspace_id
       AND deleted_at IS NULL
       AND status NOT IN ('completed', 'archived')
       AND id <> NEW.id;
    IF v_active >= v_cap THEN
      RAISE EXCEPTION 'Active project limit reached for this plan (% projects)', v_cap USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION private.project_update_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_role text := private.get_workspace_role(NEW.workspace_id);
BEGIN
  IF v_role = 'collaborator' THEN
    IF OLD.status IN ('completed', 'archived') AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'Collaborators cannot reopen completed or archived projects'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.status IN ('completed', 'archived') AND OLD.status NOT IN ('completed', 'archived') THEN
      RAISE EXCEPTION 'Collaborators cannot complete or archive projects'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF (to_jsonb(NEW) - 'title' - 'summary' - 'tags' - 'status' - 'updated_at') IS DISTINCT FROM
       (to_jsonb(OLD) - 'title' - 'summary' - 'tags' - 'status' - 'updated_at') THEN
      RAISE EXCEPTION 'Collaborators may only edit title, summary, tags, and non-completing status'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------
-- 19.2 Project briefs & atomic create_project_from_brief()
-- ---------------------------------------------------------------------
CREATE TABLE public.project_briefs (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id          UUID NOT NULL,
  project_id            UUID NOT NULL UNIQUE,
  brief_id              TEXT REFERENCES public.briefs(id) ON DELETE SET NULL,
  title                 TEXT NOT NULL,
  prompt                TEXT NOT NULL,
  context               TEXT,
  constraints           TEXT[] NOT NULL DEFAULT '{}',
  required_deliverables TEXT[] NOT NULL DEFAULT '{}',
  status                TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'fulfilled', 'amended')),
  created_at            TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  CONSTRAINT project_briefs_project_tenant_fk FOREIGN KEY (project_id, workspace_id)
    REFERENCES public.projects(id, workspace_id) ON DELETE CASCADE
);

CREATE INDEX project_briefs_ws_idx ON public.project_briefs (workspace_id);

ALTER TABLE public.project_briefs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_briefs FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.project_briefs FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.project_briefs TO authenticated;
GRANT ALL ON public.project_briefs TO service_role;

CREATE POLICY project_briefs_select ON public.project_briefs
  FOR SELECT TO authenticated
  USING (
    EXISTS (SELECT 1 FROM public.projects p WHERE p.id = project_id AND p.deleted_at IS NULL)
    AND (
      workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
      OR project_id IN (SELECT private.my_assigned_project_ids())
    )
  );

CREATE POLICY project_briefs_write_staff ON public.project_briefs
  FOR ALL TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

CREATE TRIGGER project_briefs_set_updated_at
  BEFORE UPDATE ON public.project_briefs
  FOR EACH ROW EXECUTE FUNCTION private.set_updated_at();

CREATE OR REPLACE FUNCTION public.create_project_from_brief(
  p_workspace_id UUID,
  p_title        TEXT,
  p_brief_id     TEXT DEFAULT NULL,
  p_summary      TEXT DEFAULT NULL,
  p_prompt       TEXT DEFAULT NULL,
  p_constraints  TEXT[] DEFAULT '{}'
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid        uuid := (SELECT auth.uid());
  v_role       text;
  v_proj_id    uuid;
  v_brief      public.briefs%ROWTYPE;
  v_req_delivs text[];
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  v_role := private.get_workspace_role(p_workspace_id);
  IF coalesce(v_role, '') NOT IN ('owner','admin','member') THEN
    RAISE EXCEPTION 'Only workspace staff can create projects' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_title IS NULL OR char_length(trim(p_title)) = 0 THEN
    RAISE EXCEPTION 'Project title is required' USING ERRCODE = 'check_violation';
  END IF;

  IF p_brief_id IS NOT NULL THEN
    SELECT * INTO v_brief FROM public.briefs WHERE id = p_brief_id AND is_official = true;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Brief not found' USING ERRCODE = 'no_data_found';
    END IF;
  END IF;

  INSERT INTO public.projects (
    workspace_id, brief_id, title, client_name, summary, status, created_by
  ) VALUES (
    p_workspace_id,
    p_brief_id,
    trim(p_title),
    coalesce(v_brief.client_name, 'Independent Production'),
    coalesce(p_summary, v_brief.deliverables_spec),
    'draft',
    v_uid
  )
  RETURNING id INTO v_proj_id;

  IF p_brief_id IS NOT NULL THEN
    SELECT coalesce(array_agg(bd.title ORDER BY bd.sort_order), '{}')
      INTO v_req_delivs
      FROM public.brief_deliverables bd
     WHERE bd.brief_id = p_brief_id;

    INSERT INTO public.project_briefs (
      workspace_id, project_id, brief_id, title, prompt, constraints, required_deliverables
    ) VALUES (
      p_workspace_id, v_proj_id, p_brief_id, v_brief.title,
      coalesce(p_prompt, v_brief.deliverables_spec),
      coalesce(NULLIF(p_constraints, '{}'), v_brief.constraints),
      v_req_delivs
    );

    INSERT INTO public.project_checklist_items (
      workspace_id, project_id, brief_deliverable_id, title, sort_order
    )
    SELECT p_workspace_id, v_proj_id, bd.id, bd.title, bd.sort_order
      FROM public.brief_deliverables bd
     WHERE bd.brief_id = p_brief_id
     ORDER BY bd.sort_order;
  ELSIF p_prompt IS NOT NULL AND char_length(trim(p_prompt)) > 0 THEN
    INSERT INTO public.project_briefs (
      workspace_id, project_id, title, prompt, constraints
    ) VALUES (
      p_workspace_id, v_proj_id, trim(p_title), trim(p_prompt), coalesce(p_constraints, '{}')
    );
  END IF;

  RETURN v_proj_id;
END $$;

REVOKE ALL ON FUNCTION public.create_project_from_brief(uuid, text, text, text, text, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_project_from_brief(uuid, text, text, text, text, text[]) TO authenticated;

-- ---------------------------------------------------------------------
-- 19.3 Clients: archived clients do not consume active client quota
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.client_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_cap    bigint;
  v_active int;
BEGIN
  IF NEW.deleted_at IS NOT NULL OR NEW.status = 'archived' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL AND OLD.status <> 'archived' THEN
    RETURN NEW;
  END IF;

  PERFORM 1 FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;
  v_cap := private.entitlement(NEW.workspace_id, 'max_active_clients');
  IF v_cap <> -1 THEN
    SELECT count(*) INTO v_active
      FROM public.clients
     WHERE workspace_id = NEW.workspace_id
       AND deleted_at IS NULL
       AND status <> 'archived'
       AND id <> NEW.id;
    IF v_active >= v_cap THEN
      RAISE EXCEPTION 'Active client limit reached for this plan (% clients)', v_cap USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS clients_quota ON public.clients;
CREATE TRIGGER clients_quota
  BEFORE INSERT OR UPDATE OF status, deleted_at ON public.clients
  FOR EACH ROW EXECUTE FUNCTION private.client_quota_guard();

-- ---------------------------------------------------------------------
-- 19.4 Project assignments: active-project guard & RPCs
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.assignee_before_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_del timestamptz;
BEGIN
  SELECT deleted_at INTO v_del
    FROM public.projects
   WHERE id = NEW.project_id AND workspace_id = NEW.workspace_id
     FOR UPDATE;
  IF NOT FOUND OR v_del IS NOT NULL THEN
    RAISE EXCEPTION 'Project not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.workspace_members
     WHERE workspace_id = NEW.workspace_id
       AND user_id = NEW.user_id
       AND role IN ('owner','admin','member','collaborator')
  ) THEN
    RAISE EXCEPTION 'Assignee must be a (non-client) member of the workspace' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.assign_project_member(
  p_project_id UUID,
  p_user_id    UUID
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_ws   uuid;
  v_del  timestamptz;
  v_role text;
  v_id   uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT workspace_id, deleted_at INTO v_ws, v_del
    FROM public.projects
   WHERE id = p_project_id
     FOR UPDATE;
  IF NOT FOUND OR v_del IS NOT NULL THEN
    RAISE EXCEPTION 'Project not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  v_role := private.get_workspace_role(v_ws);
  IF coalesce(v_role, '') NOT IN ('owner','admin') THEN
    RAISE EXCEPTION 'Only workspace owners and admins can assign project members' USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO public.project_assignees (workspace_id, project_id, user_id)
  VALUES (v_ws, p_project_id, p_user_id)
  ON CONFLICT (project_id, user_id) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NOT NULL AND p_user_id <> v_uid THEN
    INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
    VALUES (p_user_id, v_ws, 'system_alert', 'Assigned to a project',
            'You were assigned to a project.', '/workspaces/' || v_ws || '/projects/' || p_project_id);
  END IF;

  IF v_id IS NULL THEN
    SELECT id INTO v_id FROM public.project_assignees WHERE project_id = p_project_id AND user_id = p_user_id;
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.unassign_project_member(
  p_project_id UUID,
  p_user_id    UUID
)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_ws   uuid;
  v_role text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT workspace_id INTO v_ws FROM public.projects WHERE id = p_project_id;
  IF NOT FOUND THEN RETURN false; END IF;

  v_role := private.get_workspace_role(v_ws);
  IF coalesce(v_role, '') NOT IN ('owner','admin') THEN
    RAISE EXCEPTION 'Only workspace owners and admins can unassign project members' USING ERRCODE = 'insufficient_privilege';
  END IF;

  DELETE FROM public.project_assignees WHERE project_id = p_project_id AND user_id = p_user_id;
  RETURN FOUND;
END $$;

REVOKE ALL ON FUNCTION public.assign_project_member(uuid, uuid), public.unassign_project_member(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assign_project_member(uuid, uuid), public.unassign_project_member(uuid, uuid) TO authenticated;

-- ---------------------------------------------------------------------
-- 19.5 Content Planner: active campaign validation & creator check
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.content_post_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_del timestamptz;
BEGIN
  IF NEW.campaign_id IS NOT NULL THEN
    SELECT deleted_at INTO v_del
      FROM public.campaigns
     WHERE id = NEW.campaign_id AND workspace_id = NEW.workspace_id;
    IF NOT FOUND OR v_del IS NOT NULL THEN
      RAISE EXCEPTION 'Campaign not found or deleted' USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER content_posts_guard
  BEFORE INSERT OR UPDATE OF campaign_id ON public.content_posts
  FOR EACH ROW EXECUTE FUNCTION private.content_post_guard();

DROP POLICY IF EXISTS content_posts_insert ON public.content_posts;
CREATE POLICY content_posts_insert ON public.content_posts FOR INSERT TO authenticated
  WITH CHECK (
    workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
    AND (created_by IS NULL OR created_by = (SELECT auth.uid()))
  );

-- ---------------------------------------------------------------------
-- 19.6 Deliverable assets guard, versioned submissions & review RPCs
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.deliverable_asset_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_ddel timestamptz;
  v_adel timestamptz;
  v_pdel timestamptz;
BEGIN
  SELECT deleted_at INTO v_ddel FROM public.deliverables
   WHERE id = NEW.deliverable_id AND workspace_id = NEW.workspace_id;
  IF NOT FOUND OR v_ddel IS NOT NULL THEN
    RAISE EXCEPTION 'Deliverable not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  SELECT a.deleted_at, p.deleted_at INTO v_adel, v_pdel
    FROM public.assets a
    JOIN public.projects p ON p.id = a.project_id
   WHERE a.id = NEW.asset_id AND a.workspace_id = NEW.workspace_id;
  IF NOT FOUND OR v_adel IS NOT NULL OR v_pdel IS NOT NULL THEN
    RAISE EXCEPTION 'Asset or parent project not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END $$;

CREATE TRIGGER deliverable_assets_guard
  BEFORE INSERT ON public.deliverable_assets
  FOR EACH ROW EXECUTE FUNCTION private.deliverable_asset_guard();

CREATE TABLE public.deliverable_submissions (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  workspace_id    UUID NOT NULL,
  deliverable_id  UUID NOT NULL,
  version_number  INT NOT NULL CHECK (version_number > 0),
  submitted_by    UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  summary         TEXT,
  asset_ids       UUID[] NOT NULL DEFAULT '{}',
  decision        TEXT NOT NULL DEFAULT 'pending'
                  CHECK (decision IN ('pending', 'approved', 'changes_requested')),
  review_feedback TEXT,
  reviewed_by     UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  submitted_at    TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  reviewed_at     TIMESTAMPTZ,
  UNIQUE (deliverable_id, version_number),
  CONSTRAINT deliverable_submissions_tenant_fk FOREIGN KEY (deliverable_id, workspace_id)
    REFERENCES public.deliverables(id, workspace_id) ON DELETE CASCADE
);

CREATE INDEX deliverable_submissions_deliv_idx
  ON public.deliverable_submissions (deliverable_id, version_number DESC);

ALTER TABLE public.deliverable_submissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.deliverable_submissions FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.deliverable_submissions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.deliverable_submissions TO authenticated;
GRANT ALL ON public.deliverable_submissions TO service_role;

CREATE OR REPLACE FUNCTION private.is_project_active(p_id UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT p_id IS NULL OR EXISTS (
    SELECT 1 FROM public.projects WHERE id = p_id AND deleted_at IS NULL
  );
$$;
REVOKE ALL ON FUNCTION private.is_project_active(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.is_project_active(uuid) TO authenticated, service_role;

DROP POLICY IF EXISTS deliverables_select ON public.deliverables;
CREATE POLICY deliverables_select ON public.deliverables FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND (SELECT private.is_project_active(project_id))
    AND (
      workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
      OR project_id IN (SELECT private.my_assigned_project_ids())
      OR (status = 'In Review' AND (workspace_id, client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))
    )
  );

CREATE POLICY deliverable_submissions_select ON public.deliverable_submissions
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.deliverables d
      WHERE d.id = deliverable_id
        AND d.deleted_at IS NULL
        AND (SELECT private.is_project_active(d.project_id))
        AND (
          d.workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
          OR d.project_id IN (SELECT private.my_assigned_project_ids())
          OR (d.status = 'In Review' AND (d.workspace_id, d.client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))
        )
    )
  );

CREATE OR REPLACE FUNCTION public.submit_deliverable_for_review(
  p_deliverable_id UUID,
  p_asset_ids      UUID[] DEFAULT '{}',
  p_summary        TEXT DEFAULT NULL
)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid   uuid := (SELECT auth.uid());
  v_del   public.deliverables%ROWTYPE;
  v_role  text;
  v_aid   uuid;
  v_ver   int;
  v_sub   uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_del FROM public.deliverables WHERE id = p_deliverable_id FOR UPDATE;
  IF NOT FOUND OR v_del.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Deliverable not found or deleted' USING ERRCODE = 'check_violation';
  END IF;

  v_role := private.get_workspace_role(v_del.workspace_id);
  IF coalesce(v_role, '') NOT IN ('owner','admin','member') THEN
    RAISE EXCEPTION 'Only workspace staff can submit deliverables for review' USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF v_del.status = 'Done' THEN
    RAISE EXCEPTION 'Completed deliverables cannot be resubmitted directly' USING ERRCODE = 'check_violation';
  END IF;

  IF p_asset_ids IS NOT NULL THEN
    FOREACH v_aid IN ARRAY p_asset_ids LOOP
      INSERT INTO public.deliverable_assets (deliverable_id, asset_id, workspace_id)
      VALUES (v_del.id, v_aid, v_del.workspace_id)
      ON CONFLICT (deliverable_id, asset_id) DO NOTHING;
    END LOOP;
  END IF;

  SELECT coalesce(max(version_number), 0) + 1
    INTO v_ver
    FROM public.deliverable_submissions
   WHERE deliverable_id = v_del.id;

  INSERT INTO public.deliverable_submissions (
    workspace_id, deliverable_id, version_number, submitted_by, summary, asset_ids
  ) VALUES (
    v_del.workspace_id, v_del.id, v_ver, v_uid, p_summary, coalesce(p_asset_ids, '{}')
  )
  RETURNING id INTO v_sub;

  UPDATE public.deliverables
     SET status = 'In Review',
         updated_at = timezone('utc', now())
   WHERE id = v_del.id;

  RETURN v_sub;
END $$;

CREATE OR REPLACE FUNCTION public.review_deliverable(
  p_deliverable_id UUID,
  p_decision       TEXT,
  p_feedback       TEXT DEFAULT NULL
)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_uid  uuid := (SELECT auth.uid());
  v_del  public.deliverables%ROWTYPE;
  v_role text;
  v_sub  uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_decision NOT IN ('Done', 'Doing') THEN
    RAISE EXCEPTION 'Decision must be Done or Doing' USING ERRCODE = 'check_violation';
  END IF;

  SELECT * INTO v_del FROM public.deliverables WHERE id = p_deliverable_id FOR UPDATE;
  IF NOT FOUND OR v_del.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Deliverable not found or deleted' USING ERRCODE = 'check_violation';
  END IF;
  IF v_del.status <> 'In Review' THEN
    RAISE EXCEPTION 'Deliverable must be In Review to submit a review decision' USING ERRCODE = 'check_violation';
  END IF;

  v_role := private.get_workspace_role(v_del.workspace_id);
  IF NOT (
    coalesce(v_role, '') IN ('owner','admin','member')
    OR (
      v_role = 'client_reviewer'
      AND EXISTS (
        SELECT 1 FROM private.my_reviewer_scope() s
         WHERE s.workspace_id = v_del.workspace_id AND s.client_id = v_del.client_id
      )
    )
  ) THEN
    RAISE EXCEPTION 'Not authorized to review this deliverable' USING ERRCODE = 'insufficient_privilege';
  END IF;

  UPDATE public.deliverables
     SET status = p_decision,
         review_feedback = p_feedback,
         updated_at = timezone('utc', now())
   WHERE id = v_del.id;

  SELECT id INTO v_sub
    FROM public.deliverable_submissions
   WHERE deliverable_id = v_del.id AND decision = 'pending'
   ORDER BY version_number DESC
   LIMIT 1;

  IF v_sub IS NOT NULL THEN
    UPDATE public.deliverable_submissions
       SET decision = CASE WHEN p_decision = 'Done' THEN 'approved' ELSE 'changes_requested' END,
           review_feedback = p_feedback,
           reviewed_by = v_uid,
           reviewed_at = timezone('utc', now())
     WHERE id = v_sub;
  END IF;

  RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.submit_deliverable_for_review(uuid, uuid[], text),
  public.review_deliverable(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_deliverable_for_review(uuid, uuid[], text),
  public.review_deliverable(uuid, text, text) TO authenticated;
