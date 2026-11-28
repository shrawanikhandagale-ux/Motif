-- =====================================================================
-- MOTIF v2.1 :: 11 Table grants (least privilege), storage, realtime, scheduled jobs
-- RLS decides WHICH rows; GRANTs decide WHICH columns/operations exist at all.
-- =====================================================================

-- 11.1 Grants -----------------------------------------------------------------------
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
GRANT ALL ON ALL TABLES IN SCHEMA public TO service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO service_role;

-- anon: public catalog, public profiles (no email), published listings, follow graph, inquiries
GRANT SELECT ON public.paths, public.lessons, public.briefs, public.brief_deliverables, public.skills, public.resources,
                public.plans, public.feature_entitlements, public.marketplace_listings, public.user_follows TO anon;
GRANT SELECT (id, full_name, handle, bio, avatar_url, website, is_public, created_at, updated_at) ON public.profiles TO anon;
GRANT INSERT (listing_id, buyer_email, subject, message) ON public.marketplace_inquiries TO anon;

-- authenticated: read-only reference + catalog
GRANT SELECT ON public.paths, public.lessons, public.briefs, public.brief_deliverables, public.skills, public.resources,
                public.plans, public.feature_entitlements TO authenticated;
-- Platform-admin catalog management (RLS gates it to app_metadata.platform_role = 'admin')
GRANT INSERT, UPDATE, DELETE ON public.paths, public.lessons, public.briefs, public.brief_deliverables, public.skills,
                public.resources, public.plans, public.feature_entitlements TO authenticated;

-- Identity: email, plan columns and token hashes are never client-readable/writable
GRANT SELECT (id, full_name, handle, bio, avatar_url, website, is_public, created_at, updated_at) ON public.profiles TO authenticated;
GRANT UPDATE (full_name, handle, bio, avatar_url, website, is_public) ON public.profiles TO authenticated;
GRANT SELECT, DELETE ON public.workspaces TO authenticated;
GRANT INSERT (name, slug, type, logo_url, created_by) ON public.workspaces TO authenticated;
GRANT UPDATE (name, slug, logo_url) ON public.workspaces TO authenticated;
GRANT SELECT, DELETE ON public.workspace_members TO authenticated;
GRANT UPDATE (role) ON public.workspace_members TO authenticated;
GRANT SELECT (id, workspace_id, email, role, client_id, status, invited_by, expires_at, created_at) ON public.workspace_invitations TO authenticated;
GRANT DELETE ON public.workspace_invitations TO authenticated;

-- Personal data
GRANT SELECT, INSERT, DELETE ON public.user_progress, public.user_saved_resources TO authenticated;
GRANT SELECT, DELETE ON public.user_skills TO authenticated;
GRANT INSERT (user_id, skill_id) ON public.user_skills TO authenticated;

-- Tenant tables (full CRUD surface; RLS narrows rows)
GRANT SELECT, INSERT, UPDATE, DELETE ON public.projects, public.project_checklist_items, public.assets, public.asset_handoffs,
  public.marketplace_listings, public.campaigns, public.content_posts, public.channel_connections, public.clients,
  public.client_financials, public.deliverables TO authenticated;
GRANT SELECT, DELETE ON public.project_assignees TO authenticated;
GRANT INSERT (workspace_id, project_id, user_id) ON public.project_assignees TO authenticated;
GRANT SELECT, DELETE ON public.publishing_jobs TO authenticated;
GRANT INSERT (workspace_id, content_post_id, channel, scheduled_for) ON public.publishing_jobs TO authenticated;
GRANT SELECT ON public.marketplace_inquiries TO authenticated;
GRANT INSERT (listing_id, buyer_email, subject, message) ON public.marketplace_inquiries TO authenticated;
GRANT UPDATE (status) ON public.marketplace_inquiries TO authenticated;

-- Analyze (read-only for clients; written by triggers/service role)
GRANT SELECT ON public.proven_skills, public.workspace_telemetry_events, public.activity_feed,
                public.subscriptions, public.usage_records TO authenticated;
GRANT SELECT, DELETE ON public.loopback_insights TO authenticated;
GRANT UPDATE (is_resolved, resolved_at) ON public.loopback_insights TO authenticated;

-- Social / moderation / notifications
GRANT SELECT, INSERT, DELETE ON public.user_follows, public.user_blocks TO authenticated;
GRANT SELECT ON public.abuse_reports TO authenticated;
GRANT INSERT (reporter_id, target_type, target_id, reason, details) ON public.abuse_reports TO authenticated;
GRANT UPDATE (status) ON public.abuse_reports TO authenticated;
GRANT SELECT, INSERT ON public.admin_audit_logs TO authenticated;
GRANT SELECT, DELETE ON public.notifications TO authenticated;
GRANT UPDATE (is_read) ON public.notifications TO authenticated;
-- billing_webhook_events: no grants to anon/authenticated at all

-- 11.2 Storage (spec 6). RLS on storage.objects is already enabled by Supabase; it is owned
-- by supabase_storage_admin, so ALTER TABLE ... FORCE is not permitted from migrations.
-- -------------------------------------------------------------------------------------
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES
  ('avatars', 'avatars', true, 2097152, ARRAY['image/jpeg','image/png','image/webp']),
  ('studio-assets', 'studio-assets', false, 104857600, ARRAY[
      'image/jpeg','image/png','image/webp','image/gif','image/svg+xml','application/pdf','application/zip',
      'application/x-zip-compressed','application/postscript','font/otf','font/ttf','font/woff','font/woff2']),
  ('course-materials', 'course-materials', true, 52428800, ARRAY[
      'application/pdf','application/zip','application/x-zip-compressed','application/octet-stream',
      'font/otf','font/ttf','font/woff','font/woff2','image/png','image/jpeg'])
ON CONFLICT (id) DO UPDATE SET public = EXCLUDED.public, file_size_limit = EXCLUDED.file_size_limit,
                               allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Avatars: {user_id}/{filename}
CREATE POLICY "avatars_public_read" ON storage.objects FOR SELECT TO public USING (bucket_id = 'avatars');
CREATE POLICY "avatars_owner_write" ON storage.objects FOR ALL TO authenticated
  USING (bucket_id = 'avatars' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text)
  WITH CHECK (bucket_id = 'avatars' AND (storage.foldername(name))[1] = (SELECT auth.uid())::text);

-- course-materials: public read, platform-admin write
CREATE POLICY "course_materials_public_read" ON storage.objects FOR SELECT TO public USING (bucket_id = 'course-materials');
CREATE POLICY "course_materials_admin_write" ON storage.objects FOR ALL TO authenticated
  USING (bucket_id = 'course-materials' AND (SELECT private.is_platform_admin()))
  WITH CHECK (bucket_id = 'course-materials' AND (SELECT private.is_platform_admin()));

-- studio-assets: {workspace_id}/projects/{project_id}/{asset_id}/{filename}
--   segment [1] = workspace, [2] = literal 'projects', [3] = project
CREATE POLICY "studio_assets_select" ON storage.objects FOR SELECT TO authenticated
USING (bucket_id = 'studio-assets' AND (storage.foldername(name))[2] = 'projects' AND (
     (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin','member')
  OR (SELECT private.collab_can_access_project(private.safe_uuid((storage.foldername(name))[1]), private.safe_uuid((storage.foldername(name))[3])))));

CREATE POLICY "studio_assets_insert" ON storage.objects FOR INSERT TO authenticated
WITH CHECK (bucket_id = 'studio-assets' AND (storage.foldername(name))[2] = 'projects' AND (
     (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin','member')
  OR (SELECT private.collab_can_access_project(private.safe_uuid((storage.foldername(name))[1]), private.safe_uuid((storage.foldername(name))[3])))));

CREATE POLICY "studio_assets_update" ON storage.objects FOR UPDATE TO authenticated   -- upsert / move
USING (bucket_id = 'studio-assets' AND (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin','member'))
WITH CHECK (bucket_id = 'studio-assets' AND (storage.foldername(name))[2] = 'projects'
            AND (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin','member'));

CREATE POLICY "studio_assets_delete" ON storage.objects FOR DELETE TO authenticated
USING (bucket_id = 'studio-assets' AND (SELECT private.get_workspace_role(private.safe_uuid((storage.foldername(name))[1]))) IN ('owner','admin'));

-- 11.3 Realtime: only tables the UI subscribes to (Realtime evaluates RLS per subscriber)
-- -------------------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    FOREACH t IN ARRAY ARRAY['notifications','deliverables','content_posts','publishing_jobs','loopback_insights','project_checklist_items','projects','assets'] LOOP
      IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
        EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
      END IF;
    END LOOP;
  END IF;
END $$;
-- Full old-row images so clients can react to status transitions
ALTER TABLE public.deliverables REPLICA IDENTITY FULL;
ALTER TABLE public.content_posts REPLICA IDENTITY FULL;

-- 11.4 Scheduled maintenance (pg_cron) -----------------------------------------------
SELECT cron.schedule('motif-partitions',      '0 3 25 * *', $$SELECT private.ensure_monthly_partitions('public.workspace_telemetry_events'::regclass, 3);
                                                              SELECT private.ensure_monthly_partitions('public.activity_feed'::regclass, 3);$$);
SELECT cron.schedule('motif-retention',       '30 3 1 * *', $$SELECT private.purge_old_partitions('public.workspace_telemetry_events'::regclass, 18);
                                                              SELECT private.purge_old_partitions('public.activity_feed'::regclass, 24);$$);
SELECT cron.schedule('motif-loopback',        '15 2 * * *', $$SELECT private.compute_loopback_insights()$$);
SELECT cron.schedule('motif-expire-invites',  '*/30 * * * *', $$UPDATE public.workspace_invitations SET status = 'expired' WHERE status = 'pending' AND expires_at < now()$$);
SELECT cron.schedule('motif-reset-usage',     '5 0 1 * *',  $$UPDATE public.usage_records SET posts_published_this_month = 0$$);
SELECT cron.schedule('motif-purge-webhooks',  '45 3 * * 0', $$DELETE FROM public.billing_webhook_events WHERE processed_at < now() - interval '90 days'$$);
-- Publishing worker tick: enable after deploying the edge function (needs project URL + secret; see README)
