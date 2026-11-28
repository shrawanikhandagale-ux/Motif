-- =====================================================================
-- MOTIF v2.1 :: 09 Row-Level Security: policy matrix for every table
-- Conventions
--   STAFF  = owner | admin | member        ADMINS = owner | admin
--   (SELECT private.my_workspace_ids(...)) is an uncorrelated subplan => evaluated once/statement
--   Policies visible to `anon` never call private.* helpers (anon has no EXECUTE on them)
-- =====================================================================

-- Extra helpers needed by policies --------------------------------------------
CREATE OR REPLACE FUNCTION private.collab_can_access_project(ws UUID, p UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public.project_assignees pa
                 JOIN public.workspace_members wm ON wm.workspace_id = pa.workspace_id AND wm.user_id = pa.user_id AND wm.role = 'collaborator'
                 WHERE pa.workspace_id = ws AND pa.project_id = p AND pa.user_id = (SELECT auth.uid()));
$$;
-- Has `other` blocked the current user? (blocks are private to the blocker, so this must bypass RLS)
CREATE OR REPLACE FUNCTION private.is_blocked_by(other UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = '' STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_blocks WHERE blocker_id = other AND blocked_id = (SELECT auth.uid()));
$$;
REVOKE ALL ON FUNCTION private.collab_can_access_project(uuid, uuid), private.is_blocked_by(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.collab_can_access_project(uuid, uuid), private.is_blocked_by(uuid) TO authenticated, service_role;

-- Enable / force RLS (spec 3.1) -----------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['paths','lessons','briefs','brief_deliverables','skills','resources','plans','feature_entitlements'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY[
    'profiles','workspaces','workspace_members','workspace_invitations','user_progress','user_skills','user_saved_resources',
    'projects','project_assignees','project_checklist_items','assets','asset_handoffs','marketplace_listings','campaigns',
    'content_posts','channel_connections','publishing_jobs','clients','client_financials','deliverables','proven_skills',
    'workspace_telemetry_events','loopback_insights','subscriptions','usage_records','billing_webhook_events',
    'marketplace_inquiries','user_follows','user_blocks','abuse_reports','admin_audit_logs','notifications','activity_feed'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY', t);
  END LOOP;
END $$;

-- ===== Identity & Workspaces ====================================================
CREATE POLICY profiles_select_anon ON public.profiles FOR SELECT TO anon USING (is_public);
CREATE POLICY profiles_select_auth ON public.profiles FOR SELECT TO authenticated
  USING (is_public OR id = (SELECT auth.uid()) OR (SELECT private.shares_workspace_with(id)));
CREATE POLICY profiles_update_own ON public.profiles FOR UPDATE TO authenticated
  USING (id = (SELECT auth.uid())) WITH CHECK (id = (SELECT auth.uid()));
-- INSERT: auth trigger only.  DELETE: cascade from auth.users only.

CREATE POLICY workspaces_select_members ON public.workspaces FOR SELECT TO authenticated
  USING (id IN (SELECT private.my_workspace_ids()));
CREATE POLICY workspaces_insert_studio ON public.workspaces FOR INSERT TO authenticated
  WITH CHECK (type = 'studio' AND created_by = (SELECT auth.uid()));
CREATE POLICY workspaces_update_admins ON public.workspaces FOR UPDATE TO authenticated
  USING (id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])))
  WITH CHECK (id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY workspaces_delete_owner ON public.workspaces FOR DELETE TO authenticated
  USING (type = 'studio' AND id IN (SELECT private.my_workspace_ids(ARRAY['owner'])));

-- user_id = auth.uid() is evaluated directly (no helper) so this table can never recurse (spec 2.2)
CREATE POLICY members_select ON public.workspace_members FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid())
         OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member','collaborator'])));
-- No INSERT policy: memberships are created only by accept_workspace_invitation() / workspace creation.
CREATE POLICY members_update_owner ON public.workspace_members FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner'])));
CREATE POLICY members_delete ON public.workspace_members FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid())
         OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner']))
         OR (role NOT IN ('owner','admin') AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['admin']))));

CREATE POLICY invitations_select ON public.workspace_invitations FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))
         OR (status = 'pending' AND email = lower((SELECT auth.jwt()) ->> 'email')));
CREATE POLICY invitations_delete_admins ON public.workspace_invitations FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
-- INSERT/UPDATE: create_/accept_/revoke_workspace_invitation() RPCs only (token hash never touches clients)

-- ===== LEARN: public catalog, platform-admin writes ============================
CREATE POLICY paths_public_read ON public.paths FOR SELECT TO anon, authenticated USING (is_published);
CREATE POLICY lessons_public_read ON public.lessons FOR SELECT TO anon, authenticated USING (is_published);
CREATE POLICY briefs_public_read ON public.briefs FOR SELECT TO anon, authenticated USING (is_official);
CREATE POLICY brief_deliverables_public_read ON public.brief_deliverables FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY skills_public_read ON public.skills FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY resources_public_read ON public.resources FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY plans_public_read ON public.plans FOR SELECT TO anon, authenticated USING (is_active);
CREATE POLICY entitlements_public_read ON public.feature_entitlements FOR SELECT TO anon, authenticated USING (true);

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['paths','lessons','briefs','brief_deliverables','skills','resources','plans','feature_entitlements'] LOOP
    EXECUTE format('CREATE POLICY %I ON public.%I FOR ALL TO authenticated USING ((SELECT private.is_platform_admin())) WITH CHECK ((SELECT private.is_platform_admin()))',
                   t || '_platform_admin_all', t);
  END LOOP;
END $$;

CREATE POLICY user_progress_own ON public.user_progress FOR ALL TO authenticated
  USING (user_id = (SELECT auth.uid())) WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY user_skills_select_own ON public.user_skills FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY user_skills_insert_own ON public.user_skills FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()) AND proven_in_studio = false);   -- "proven" is set only by DB triggers
CREATE POLICY user_skills_delete_own ON public.user_skills FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY saved_resources_select_own ON public.user_saved_resources FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY saved_resources_insert_own ON public.user_saved_resources FOR INSERT TO authenticated WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY saved_resources_delete_own ON public.user_saved_resources FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));

-- ===== CREATE ====================================================================
CREATE POLICY projects_select ON public.projects FOR SELECT TO authenticated
  USING (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                 OR id IN (SELECT private.my_assigned_project_ids())));
CREATE POLICY projects_insert_staff ON public.projects FOR INSERT TO authenticated
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])) AND created_by = (SELECT auth.uid()));
CREATE POLICY projects_update ON public.projects FOR UPDATE TO authenticated
  USING (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                 OR id IN (SELECT private.my_assigned_project_ids())))
  WITH CHECK (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                      OR id IN (SELECT private.my_assigned_project_ids())));
CREATE POLICY projects_delete_admins ON public.projects FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY assignees_select ON public.project_assignees FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
         OR project_id IN (SELECT private.my_assigned_project_ids()));
CREATE POLICY assignees_insert_admins ON public.project_assignees FOR INSERT TO authenticated
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY assignees_delete_admins ON public.project_assignees FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY checklist_select ON public.project_checklist_items FOR SELECT TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
         OR project_id IN (SELECT private.my_assigned_project_ids()));
CREATE POLICY checklist_insert_staff ON public.project_checklist_items FOR INSERT TO authenticated
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY checklist_update ON public.project_checklist_items FOR UPDATE TO authenticated   -- collaborators: completion only (trigger)
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
         OR project_id IN (SELECT private.my_assigned_project_ids()))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
              OR project_id IN (SELECT private.my_assigned_project_ids()));
CREATE POLICY checklist_delete_staff ON public.project_checklist_items FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

CREATE POLICY assets_select ON public.assets FOR SELECT TO authenticated
  USING (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                 OR project_id IN (SELECT private.my_assigned_project_ids())));
CREATE POLICY assets_insert ON public.assets FOR INSERT TO authenticated
  WITH CHECK (created_by = (SELECT auth.uid()) AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                                    OR project_id IN (SELECT private.my_assigned_project_ids())));
CREATE POLICY assets_update ON public.assets FOR UPDATE TO authenticated
  USING (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                 OR (created_by = (SELECT auth.uid()) AND project_id IN (SELECT private.my_assigned_project_ids()))))
  WITH CHECK (deleted_at IS NULL AND (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
                                      OR (created_by = (SELECT auth.uid()) AND project_id IN (SELECT private.my_assigned_project_ids()))));
CREATE POLICY assets_delete_admins ON public.assets FOR DELETE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY handoffs_select ON public.asset_handoffs FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY handoffs_insert ON public.asset_handoffs FOR INSERT TO authenticated WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY handoffs_update ON public.asset_handoffs FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY handoffs_delete_admins ON public.asset_handoffs FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

-- ===== MARKET ====================================================================
CREATE POLICY listings_select_anon ON public.marketplace_listings FOR SELECT TO anon USING (is_published);
CREATE POLICY listings_select_auth ON public.marketplace_listings FOR SELECT TO authenticated
  USING (is_published OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY listings_insert_staff ON public.marketplace_listings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT auth.uid()) AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY listings_update ON public.marketplace_listings FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))
         OR (seller_id = (SELECT auth.uid()) AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))
         OR (seller_id = (SELECT auth.uid()) AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))));
CREATE POLICY listings_delete_admins ON public.marketplace_listings FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY campaigns_select ON public.campaigns FOR SELECT TO authenticated USING (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY campaigns_insert ON public.campaigns FOR INSERT TO authenticated WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY campaigns_update ON public.campaigns FOR UPDATE TO authenticated
  USING (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY campaigns_delete_admins ON public.campaigns FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY content_posts_select ON public.content_posts FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY content_posts_insert ON public.content_posts FOR INSERT TO authenticated WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY content_posts_update ON public.content_posts FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY content_posts_delete_admins ON public.content_posts FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY channels_select ON public.channel_connections FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY channels_insert_admins ON public.channel_connections FOR INSERT TO authenticated WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY channels_update_admins ON public.channel_connections FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))) WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY channels_delete_admins ON public.channel_connections FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY jobs_select ON public.publishing_jobs FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY jobs_insert ON public.publishing_jobs FOR INSERT TO authenticated   -- manual enqueue; state transitions are service-role only
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
              AND status = 'queued' AND retry_count = 0 AND executed_at IS NULL
              AND (SELECT private.entitlement(workspace_id, 'auto_publishing')) = 1);
CREATE POLICY jobs_delete_admins ON public.publishing_jobs FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY inquiries_select ON public.marketplace_inquiries FOR SELECT TO authenticated
  USING (buyer_user_id = (SELECT auth.uid()) OR workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY inquiries_insert ON public.marketplace_inquiries FOR INSERT TO anon, authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM public.marketplace_listings l WHERE l.id = listing_id AND l.is_published));
CREATE POLICY inquiries_update_seller ON public.marketplace_inquiries FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])))
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));

-- ===== MANAGE ====================================================================
CREATE POLICY clients_select ON public.clients FOR SELECT TO authenticated USING (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY clients_insert_admins ON public.clients FOR INSERT TO authenticated WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY clients_update_admins ON public.clients FOR UPDATE TO authenticated
  USING (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])))
  WITH CHECK (deleted_at IS NULL AND workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY clients_delete_admins ON public.clients FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY client_financials_admins ON public.client_financials FOR ALL TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))) WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

CREATE POLICY deliverables_select ON public.deliverables FOR SELECT TO authenticated
  USING (deleted_at IS NULL AND (
           workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
        OR project_id IN (SELECT private.my_assigned_project_ids())
        OR (status = 'In Review' AND (workspace_id, client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))));
CREATE POLICY deliverables_insert_staff ON public.deliverables FOR INSERT TO authenticated
  WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY deliverables_update ON public.deliverables FOR UPDATE TO authenticated
  USING (deleted_at IS NULL AND (
           workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
        OR (status = 'In Review' AND (workspace_id, client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))))
  WITH CHECK (deleted_at IS NULL AND (
           workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))
        OR (status IN ('In Review','Done','Doing') AND (workspace_id, client_id) IN (SELECT s.workspace_id, s.client_id FROM private.my_reviewer_scope() s))));
CREATE POLICY deliverables_delete_admins ON public.deliverables FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

-- ===== ANALYZE =====================================================================
CREATE POLICY proven_skills_select ON public.proven_skills FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid())
         OR EXISTS (SELECT 1 FROM public.projects p WHERE p.id = project_id
                    AND p.workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member']))));
CREATE POLICY telemetry_select ON public.workspace_telemetry_events FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY insights_select ON public.loopback_insights FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
CREATE POLICY insights_update_admins ON public.loopback_insights FOR UPDATE TO authenticated
  USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))) WITH CHECK (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));
CREATE POLICY insights_delete_admins ON public.loopback_insights FOR DELETE TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin'])));

-- ===== Billing ======================================================================
CREATE POLICY subscriptions_select ON public.subscriptions FOR SELECT TO authenticated
  USING ((owner_type = 'user' AND owner_id = (SELECT auth.uid()))
         OR (owner_type = 'workspace' AND owner_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))));
CREATE POLICY usage_select ON public.usage_records FOR SELECT TO authenticated
  USING ((owner_type = 'user' AND owner_id = (SELECT auth.uid()))
         OR (owner_type = 'workspace' AND owner_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin']))));
-- billing_webhook_events: FORCE RLS + zero policies + zero grants => service_role only

-- ===== Social / moderation / notifications =========================================
CREATE POLICY follows_select_public ON public.user_follows FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY follows_insert_self ON public.user_follows FOR INSERT TO authenticated
  WITH CHECK (follower_id = (SELECT auth.uid()) AND NOT (SELECT private.is_blocked_by(following_id)));
CREATE POLICY follows_delete_self ON public.user_follows FOR DELETE TO authenticated USING (follower_id = (SELECT auth.uid()));

CREATE POLICY blocks_select_own ON public.user_blocks FOR SELECT TO authenticated USING (blocker_id = (SELECT auth.uid()));
CREATE POLICY blocks_insert_own ON public.user_blocks FOR INSERT TO authenticated WITH CHECK (blocker_id = (SELECT auth.uid()));
CREATE POLICY blocks_delete_own ON public.user_blocks FOR DELETE TO authenticated USING (blocker_id = (SELECT auth.uid()));

CREATE POLICY reports_select ON public.abuse_reports FOR SELECT TO authenticated
  USING (reporter_id = (SELECT auth.uid()) OR (SELECT private.is_platform_admin()));
CREATE POLICY reports_insert ON public.abuse_reports FOR INSERT TO authenticated WITH CHECK (reporter_id = (SELECT auth.uid()) AND status = 'pending');
CREATE POLICY reports_update_admin ON public.abuse_reports FOR UPDATE TO authenticated
  USING ((SELECT private.is_platform_admin())) WITH CHECK ((SELECT private.is_platform_admin()));

CREATE POLICY audit_select_admin ON public.admin_audit_logs FOR SELECT TO authenticated USING ((SELECT private.is_platform_admin()));
CREATE POLICY audit_insert_admin ON public.admin_audit_logs FOR INSERT TO authenticated
  WITH CHECK ((SELECT private.is_platform_admin()) AND admin_id = (SELECT auth.uid()));

CREATE POLICY notifications_select_own ON public.notifications FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
CREATE POLICY notifications_update_own ON public.notifications FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid())) WITH CHECK (user_id = (SELECT auth.uid()));
CREATE POLICY notifications_delete_own ON public.notifications FOR DELETE TO authenticated USING (user_id = (SELECT auth.uid()));

CREATE POLICY activity_select ON public.activity_feed FOR SELECT TO authenticated USING (workspace_id IN (SELECT private.my_workspace_ids(ARRAY['owner','admin','member'])));
