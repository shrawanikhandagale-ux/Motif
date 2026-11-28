-- =====================================================================
-- MOTIF v2.1 :: 06 Indexes
-- Rules: (1) index every FK used in joins/cascades, (2) lead with workspace_id for
-- tenant queries, (3) partial indexes for soft-delete and queue hot paths,
-- (4) cover the columns RLS helper functions filter on.
-- =====================================================================
-- RLS hot path: every policy resolves "my workspaces" through these
CREATE INDEX workspace_members_user_idx        ON public.workspace_members (user_id, workspace_id) INCLUDE (role, client_id);
CREATE INDEX workspace_members_client_idx      ON public.workspace_members (client_id) WHERE client_id IS NOT NULL;
CREATE INDEX project_assignees_user_idx        ON public.project_assignees (user_id, project_id);
CREATE INDEX project_assignees_workspace_idx   ON public.project_assignees (workspace_id);
CREATE INDEX workspace_invitations_ws_idx      ON public.workspace_invitations (workspace_id, status);
CREATE INDEX workspace_invitations_email_idx   ON public.workspace_invitations (email) WHERE status = 'pending';
CREATE INDEX workspace_invitations_invited_by  ON public.workspace_invitations (invited_by);
CREATE INDEX workspaces_created_by_idx         ON public.workspaces (created_by);
CREATE INDEX workspaces_plan_id_idx            ON public.workspaces (plan_id);

-- LEARN
CREATE INDEX lessons_path_idx                  ON public.lessons (path_id, stage_number, lesson_order);
CREATE INDEX lessons_skill_idx                 ON public.lessons (associated_skill_id) WHERE associated_skill_id IS NOT NULL;
CREATE INDEX briefs_path_idx                   ON public.briefs (path_id);
CREATE INDEX brief_deliverables_brief_idx      ON public.brief_deliverables (brief_id, sort_order);
CREATE INDEX resources_domain_idx              ON public.resources (domain, category);
CREATE INDEX user_skills_skill_idx             ON public.user_skills (skill_id);
CREATE INDEX user_saved_resources_resource_idx ON public.user_saved_resources (resource_id);

-- CREATE
CREATE INDEX projects_ws_status_idx            ON public.projects (workspace_id, status, updated_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX projects_brief_idx                ON public.projects (brief_id) WHERE brief_id IS NOT NULL;
CREATE INDEX projects_portfolio_idx            ON public.projects (workspace_id) WHERE is_portfolio_item AND deleted_at IS NULL;
CREATE INDEX projects_tags_gin                 ON public.projects USING gin (tags);
CREATE INDEX checklist_project_idx             ON public.project_checklist_items (project_id, sort_order);
CREATE INDEX checklist_workspace_idx           ON public.project_checklist_items (workspace_id);
CREATE INDEX assets_project_idx                ON public.assets (project_id, created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX assets_workspace_idx              ON public.assets (workspace_id) WHERE deleted_at IS NULL;
CREATE INDEX assets_created_by_idx             ON public.assets (created_by);
CREATE INDEX handoffs_asset_idx                ON public.asset_handoffs (asset_id, workspace_id);
CREATE INDEX handoffs_ws_status_idx            ON public.asset_handoffs (workspace_id, status);

-- MARKET
CREATE INDEX campaigns_ws_idx                  ON public.campaigns (workspace_id, status) WHERE deleted_at IS NULL;
CREATE INDEX content_posts_calendar_idx        ON public.content_posts (workspace_id, scheduled_date, scheduled_time);
CREATE INDEX content_posts_campaign_idx        ON public.content_posts (campaign_id) WHERE campaign_id IS NOT NULL;
CREATE INDEX content_posts_created_by_idx      ON public.content_posts (created_by);
-- Queue worker: tiny partial index covering only runnable work
CREATE INDEX publishing_jobs_runnable_idx      ON public.publishing_jobs (scheduled_for) WHERE status = 'queued';
CREATE INDEX publishing_jobs_stale_idx         ON public.publishing_jobs (locked_at) WHERE status = 'processing';
CREATE INDEX publishing_jobs_post_idx          ON public.publishing_jobs (content_post_id, workspace_id);
CREATE INDEX publishing_jobs_ws_idx            ON public.publishing_jobs (workspace_id, status);
CREATE INDEX listings_public_idx               ON public.marketplace_listings (category, created_at DESC) WHERE is_published;
CREATE INDEX listings_ws_idx                   ON public.marketplace_listings (workspace_id);
CREATE INDEX listings_seller_idx               ON public.marketplace_listings (seller_id);
CREATE INDEX inquiries_listing_idx             ON public.marketplace_inquiries (listing_id, workspace_id);
CREATE INDEX inquiries_ws_status_idx           ON public.marketplace_inquiries (workspace_id, status, created_at DESC);
CREATE INDEX inquiries_buyer_idx               ON public.marketplace_inquiries (buyer_user_id) WHERE buyer_user_id IS NOT NULL;

-- MANAGE
CREATE INDEX clients_ws_idx                    ON public.clients (workspace_id, status) WHERE deleted_at IS NULL;
CREATE INDEX deliverables_board_idx            ON public.deliverables (workspace_id, status, sort_order) WHERE deleted_at IS NULL;
CREATE INDEX deliverables_client_idx           ON public.deliverables (client_id, workspace_id) WHERE deleted_at IS NULL;
CREATE INDEX deliverables_project_idx          ON public.deliverables (project_id) WHERE project_id IS NOT NULL;
CREATE INDEX deliverables_review_idx           ON public.deliverables (workspace_id, client_id) WHERE status = 'In Review' AND deleted_at IS NULL;

-- ANALYZE (partitioned: indexes are created per partition automatically)
CREATE INDEX proven_skills_project_idx         ON public.proven_skills (project_id);
CREATE INDEX proven_skills_skill_idx           ON public.proven_skills (skill_id);
CREATE INDEX proven_skills_deliverable_idx     ON public.proven_skills (deliverable_id) WHERE deliverable_id IS NOT NULL;
CREATE INDEX telemetry_ws_time_idx             ON public.workspace_telemetry_events (workspace_id, created_at DESC);
CREATE INDEX telemetry_entity_idx              ON public.workspace_telemetry_events (entity_type, entity_id);
CREATE INDEX insights_open_idx                 ON public.loopback_insights (workspace_id, severity, calculated_at DESC) WHERE NOT is_resolved;

-- Billing / social
CREATE INDEX entitlements_plan_idx             ON public.feature_entitlements (plan_id);
CREATE INDEX subscriptions_owner_idx           ON public.subscriptions (owner_type, owner_id);
CREATE INDEX subscriptions_plan_idx            ON public.subscriptions (plan_id);
CREATE INDEX subscriptions_customer_idx        ON public.subscriptions (provider_customer_id);
CREATE INDEX webhook_events_time_brin          ON public.billing_webhook_events USING brin (processed_at);
CREATE INDEX follows_following_idx             ON public.user_follows (following_id, created_at DESC);
CREATE INDEX blocks_blocked_idx                ON public.user_blocks (blocked_id);
CREATE INDEX abuse_reports_queue_idx           ON public.abuse_reports (status, created_at) WHERE status IN ('pending', 'investigating');
CREATE INDEX abuse_reports_reporter_idx        ON public.abuse_reports (reporter_id);
CREATE INDEX abuse_reports_target_idx          ON public.abuse_reports (target_type, target_id);
CREATE INDEX admin_audit_admin_idx             ON public.admin_audit_logs (admin_id, created_at DESC);
CREATE INDEX notifications_inbox_idx           ON public.notifications (user_id, created_at DESC);
CREATE INDEX notifications_unread_idx          ON public.notifications (user_id) WHERE NOT is_read;
CREATE INDEX notifications_ws_idx              ON public.notifications (workspace_id) WHERE workspace_id IS NOT NULL;
CREATE INDEX activity_ws_time_idx              ON public.activity_feed (workspace_id, created_at DESC);
CREATE INDEX activity_actor_idx                ON public.activity_feed (actor_id);
