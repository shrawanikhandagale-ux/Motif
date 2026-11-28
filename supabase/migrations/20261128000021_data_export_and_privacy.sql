-- =====================================================================
-- MOTIF v2.1 :: 21 Data Export, Privacy Audit & Account Deletion (Batch 8)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 21.1 Immutable privacy audit log (retained across account deletion)
-- ---------------------------------------------------------------------
CREATE TABLE public.privacy_audit_logs (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      UUID NOT NULL, -- no FK cascade so security/privacy audit records survive deletion
  action       TEXT NOT NULL CHECK (action IN (
    'data_export_completed',
    'account_delete_requested',
    'account_delete_blocked',
    'account_delete_completed',
    'account_delete_failed'
  )),
  workspace_id UUID,
  details      JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE INDEX privacy_audit_user_time_idx
  ON public.privacy_audit_logs (user_id, created_at DESC);

ALTER TABLE public.privacy_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.privacy_audit_logs FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.privacy_audit_logs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.privacy_audit_logs TO authenticated;
GRANT ALL ON public.privacy_audit_logs TO service_role;

CREATE POLICY privacy_audit_select_own ON public.privacy_audit_logs
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

CREATE TRIGGER privacy_audit_immutable BEFORE UPDATE OR DELETE ON public.privacy_audit_logs
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();

-- ---------------------------------------------------------------------
-- 21.2 Idempotent account deletion request tracking
-- ---------------------------------------------------------------------
CREATE TABLE public.account_deletion_requests (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         UUID NOT NULL,
  idempotency_key TEXT NOT NULL,
  status          TEXT NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending', 'blocked', 'completed', 'failed')),
  error_message   TEXT,
  requested_at    TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
  completed_at    TIMESTAMPTZ,
  UNIQUE (user_id, idempotency_key)
);

ALTER TABLE public.account_deletion_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_deletion_requests FORCE ROW LEVEL SECURITY;
REVOKE ALL ON public.account_deletion_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.account_deletion_requests TO authenticated;
GRANT ALL ON public.account_deletion_requests TO service_role;

CREATE POLICY account_deletion_select_own ON public.account_deletion_requests
  FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()));

-- ---------------------------------------------------------------------
-- 21.3 Sole-owner precheck helper (service_role only)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.check_account_deletable(p_user_id UUID)
RETURNS TABLE (
  can_delete          BOOLEAN,
  blocking_workspaces JSONB
) LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  WITH blockers AS (
    SELECT w.id, w.name, w.slug
      FROM public.workspace_members m
      JOIN public.workspaces w ON w.id = m.workspace_id
     WHERE m.user_id = p_user_id
       AND m.role = 'owner'
       AND w.type = 'studio'
       AND NOT EXISTS (
         SELECT 1 FROM public.workspace_members o
          WHERE o.workspace_id = m.workspace_id AND o.role = 'owner' AND o.user_id <> p_user_id
       )
  )
  SELECT NOT EXISTS (SELECT 1 FROM blockers),
         coalesce((SELECT jsonb_agg(jsonb_build_object('id', id, 'name', name, 'slug', slug)) FROM blockers), '[]'::jsonb);
$$;

REVOKE ALL ON FUNCTION public.check_account_deletable(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_account_deletable(uuid) TO service_role;

-- ---------------------------------------------------------------------
-- 21.4 RLS-enforced paginated JSON data export (SECURITY INVOKER)
-- Runs strictly with caller RLS so reviewers/collaborators never see staff notes,
-- deleted resources, or other users' private records.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_user_data_export(
  p_workspace_id UUID DEFAULT NULL,
  p_limit        INT DEFAULT 200,
  p_offset       INT DEFAULT 0
)
RETURNS JSONB LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' STABLE AS $$
DECLARE
  v_uid    uuid := (SELECT auth.uid());
  v_lim    int  := greatest(1, least(coalesce(p_limit, 200), 500));
  v_off    int  := greatest(0, coalesce(p_offset, 0));
  v_prof   jsonb;
  v_ws     jsonb;
  v_proj   jsonb;
  v_briefs jsonb;
  v_chk    jsonb;
  v_cli    jsonb;
  v_posts  jsonb;
  v_delivs jsonb;
  v_subs   jsonb;
  v_notes  jsonb;
  v_assets jsonb;
  v_list   jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT jsonb_build_object(
    'id', p.id,
    'email', (SELECT auth.jwt()) ->> 'email',
    'full_name', p.full_name,
    'handle', p.handle,
    'bio', p.bio,
    'website', p.website,
    'is_public', p.is_public,
    'created_at', p.created_at,
    'updated_at', p.updated_at
  )
    INTO v_prof
    FROM public.profiles p
   WHERE p.id = v_uid;

  SELECT coalesce(jsonb_agg(to_jsonb(w) ORDER BY w.created_at), '[]'::jsonb)
    INTO v_ws
    FROM (
      SELECT w.id, w.name, w.slug, w.type, w.plan_id, w.created_at, m.role
        FROM public.workspaces w
        JOIN public.workspace_members m ON m.workspace_id = w.id AND m.user_id = v_uid
       WHERE (p_workspace_id IS NULL OR w.id = p_workspace_id)
       ORDER BY w.created_at
       LIMIT v_lim OFFSET v_off
    ) w;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_proj
    FROM (SELECT id, workspace_id, brief_id, title, client_name, summary, status, tags, created_at, updated_at
            FROM public.projects
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_briefs
    FROM (SELECT id, workspace_id, project_id, brief_id, title, prompt, context, constraints, required_deliverables, status, created_at, updated_at
            FROM public.project_briefs
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_chk
    FROM (SELECT id, workspace_id, project_id, title, is_completed, completed_at, sort_order, updated_at
            FROM public.project_checklist_items
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY sort_order LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_cli
    FROM (SELECT id, workspace_id, name, industry, status, contact_name, contact_email, created_at, updated_at
            FROM public.clients
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_posts
    FROM (SELECT id, workspace_id, campaign_id, title, caption, channel, scheduled_date, scheduled_time, status, created_at, updated_at
            FROM public.content_posts
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY scheduled_date LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_delivs
    FROM (SELECT id, workspace_id, client_id, project_id, title, client_name, scope_tag, status, due_date, review_feedback, created_at, updated_at
            FROM public.deliverables
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_subs
    FROM (SELECT id, workspace_id, deliverable_id, version_number, summary, decision, review_feedback, submitted_at, reviewed_at
            FROM public.deliverable_submissions
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY submitted_at LIMIT v_lim OFFSET v_off) x;

  -- RLS on deliverable_staff_notes restricts this to owner/admin/member only
  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_notes
    FROM (SELECT deliverable_id, workspace_id, notes, updated_at
            FROM public.deliverable_staff_notes
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY updated_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_assets
    FROM (SELECT id, workspace_id, project_id, title, type, file_format, file_size_bytes, storage_path, status, created_at, updated_at
            FROM public.assets
           WHERE (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  SELECT coalesce(jsonb_agg(to_jsonb(x)), '[]'::jsonb) INTO v_list
    FROM (SELECT id, workspace_id, seller_id, title, slug, tagline, category, price_cents, currency, is_published, created_at
            FROM public.marketplace_listings
           WHERE seller_id = v_uid
             AND (p_workspace_id IS NULL OR workspace_id = p_workspace_id)
           ORDER BY created_at LIMIT v_lim OFFSET v_off) x;

  RETURN jsonb_build_object(
    'exported_at', timezone('utc', now()),
    'pagination', jsonb_build_object('limit', v_lim, 'offset', v_off),
    'profile', coalesce(v_prof, '{}'::jsonb),
    'workspaces', v_ws,
    'projects', v_proj,
    'project_briefs', v_briefs,
    'checklist_items', v_chk,
    'clients', v_cli,
    'content_posts', v_posts,
    'deliverables', v_delivs,
    'deliverable_submissions', v_subs,
    'deliverable_staff_notes', v_notes,
    'assets', v_assets,
    'marketplace_listings', v_list
  );
END $$;

REVOKE ALL ON FUNCTION public.get_user_data_export(uuid, int, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_data_export(uuid, int, int) TO authenticated;
