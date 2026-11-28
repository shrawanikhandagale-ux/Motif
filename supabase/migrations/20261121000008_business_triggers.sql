-- =====================================================================
-- MOTIF v2.1 :: 08 Business triggers
-- updated_at, tenant immutability, entitlements/quotas, reviewer/collaborator column guards,
-- telemetry, activity feed, notifications, proven skills, publishing queue, plan sync, insights
-- =====================================================================

-- 8.1 updated_at + tenant immutability --------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['profiles','workspaces','projects','assets','clients','client_financials','campaigns',
                           'content_posts','deliverables','channel_connections','subscriptions','usage_records'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION private.set_updated_at()',
                   t || '_set_updated_at', t);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION private.forbid_workspace_change()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NEW.workspace_id IS DISTINCT FROM OLD.workspace_id OR NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'Rows cannot move between tenants' USING ERRCODE = 'integrity_constraint_violation';
  END IF;
  RETURN NEW;
END $$;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['projects','project_assignees','project_checklist_items','assets','asset_handoffs','clients',
                           'client_financials','campaigns','content_posts','publishing_jobs','channel_connections',
                           'marketplace_listings','deliverables'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION private.forbid_workspace_change()',
                   t || '_forbid_ws_change', t);
  END LOOP;
END $$;

-- Immutable logs ---------------------------------------------------------------
CREATE TRIGGER telemetry_immutable BEFORE UPDATE OR DELETE ON public.workspace_telemetry_events
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();
CREATE TRIGGER activity_immutable BEFORE UPDATE OR DELETE ON public.activity_feed
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();
CREATE TRIGGER admin_audit_immutable BEFORE UPDATE OR DELETE ON public.admin_audit_logs
  FOR EACH ROW EXECUTE FUNCTION private.prevent_mutation();

-- 8.2 Entitlements & quotas ---------------------------------------------------
CREATE OR REPLACE FUNCTION private.project_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_cap bigint; v_active int;
BEGIN
  IF NEW.deleted_at IS NOT NULL OR NEW.status = 'completed' THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL AND OLD.status <> 'completed' THEN RETURN NEW; END IF;  -- already counted
  PERFORM 1 FROM public.workspaces WHERE id = NEW.workspace_id FOR UPDATE;
  v_cap := private.entitlement(NEW.workspace_id, 'max_active_projects');
  IF v_cap <> -1 THEN
    SELECT count(*) INTO v_active FROM public.projects
     WHERE workspace_id = NEW.workspace_id AND deleted_at IS NULL AND status <> 'completed' AND id <> NEW.id;
    IF v_active >= v_cap THEN
      RAISE EXCEPTION 'Active project limit reached for this plan (% projects)', v_cap USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER projects_quota BEFORE INSERT OR UPDATE OF status, deleted_at ON public.projects
  FOR EACH ROW EXECUTE FUNCTION private.project_quota_guard();

CREATE OR REPLACE FUNCTION private.asset_quota_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_cap bigint; v_used bigint; v_delta bigint;
BEGIN
  v_delta := CASE WHEN NEW.deleted_at IS NULL THEN NEW.file_size_bytes ELSE 0 END
           - CASE WHEN TG_OP = 'UPDATE' AND OLD.deleted_at IS NULL THEN OLD.file_size_bytes ELSE 0 END;
  IF v_delta <= 0 THEN RETURN NEW; END IF;
  v_cap := private.entitlement(NEW.workspace_id, 'storage_bytes');
  IF v_cap <> -1 THEN
    SELECT storage_bytes_used INTO v_used FROM public.usage_records
     WHERE owner_type = 'workspace' AND owner_id = NEW.workspace_id FOR UPDATE;
    IF coalesce(v_used, 0) + v_delta > v_cap THEN
      RAISE EXCEPTION 'Storage quota exceeded for this plan' USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER assets_quota BEFORE INSERT OR UPDATE OF file_size_bytes, deleted_at ON public.assets
  FOR EACH ROW EXECUTE FUNCTION private.asset_quota_guard();

CREATE OR REPLACE FUNCTION private.asset_usage_sync()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_delta bigint := 0; v_ws uuid := coalesce(NEW.workspace_id, OLD.workspace_id);
BEGIN
  IF TG_OP IN ('INSERT','UPDATE') AND NEW.deleted_at IS NULL THEN v_delta := v_delta + NEW.file_size_bytes; END IF;
  IF TG_OP IN ('UPDATE','DELETE') AND OLD.deleted_at IS NULL THEN v_delta := v_delta - OLD.file_size_bytes; END IF;
  IF v_delta <> 0 THEN
    INSERT INTO public.usage_records (owner_type, owner_id, storage_bytes_used)
    VALUES ('workspace', v_ws, greatest(v_delta, 0))
    ON CONFLICT (owner_type, owner_id) DO UPDATE
      SET storage_bytes_used = greatest(0, public.usage_records.storage_bytes_used + v_delta),
          updated_at = timezone('utc', now());
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;
CREATE TRIGGER assets_usage AFTER INSERT OR UPDATE OF file_size_bytes, deleted_at OR DELETE ON public.assets
  FOR EACH ROW EXECUTE FUNCTION private.asset_usage_sync();

-- 8.3 Column-level guards RLS cannot express ------------------------------------
-- Client reviewers: may change only review_feedback and status (In Review -> Done|Doing)
CREATE OR REPLACE FUNCTION private.deliverable_update_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_role text := private.get_workspace_role(NEW.workspace_id);
BEGIN
  IF v_role = 'client_reviewer' THEN
    IF OLD.status <> 'In Review' THEN
      RAISE EXCEPTION 'Reviewers can only act on deliverables that are In Review' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF NEW.status NOT IN ('In Review','Done','Doing') THEN
      RAISE EXCEPTION 'Reviewers may only approve (Done) or request changes (Doing)' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF (to_jsonb(NEW) - 'review_feedback' - 'status' - 'updated_at') IS DISTINCT FROM
       (to_jsonb(OLD) - 'review_feedback' - 'status' - 'updated_at') THEN
      RAISE EXCEPTION 'Reviewers may only edit feedback and decision' USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER deliverables_update_guard BEFORE UPDATE ON public.deliverables
  FOR EACH ROW EXECUTE FUNCTION private.deliverable_update_guard();

-- Collaborators: may only toggle completion on checklist items
CREATE OR REPLACE FUNCTION private.checklist_update_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF private.get_workspace_role(NEW.workspace_id) = 'collaborator'
     AND (to_jsonb(NEW) - 'is_completed' - 'completed_at') IS DISTINCT FROM (to_jsonb(OLD) - 'is_completed' - 'completed_at') THEN
    RAISE EXCEPTION 'Collaborators may only toggle completion' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NEW.is_completed AND NOT OLD.is_completed THEN NEW.completed_at := now();
  ELSIF NOT NEW.is_completed THEN NEW.completed_at := NULL; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER checklist_update_guard BEFORE UPDATE ON public.project_checklist_items
  FOR EACH ROW EXECUTE FUNCTION private.checklist_update_guard();

-- Seller must belong to the listing workspace
CREATE OR REPLACE FUNCTION private.listing_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.workspace_members WHERE workspace_id = NEW.workspace_id
                 AND user_id = NEW.seller_id AND role IN ('owner','admin','member')) THEN
    RAISE EXCEPTION 'seller_id must be a staff member of the workspace' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER listings_guard BEFORE INSERT OR UPDATE OF seller_id ON public.marketplace_listings
  FOR EACH ROW EXECUTE FUNCTION private.listing_guard();

-- Subscription owner validation + plan sync ----------------------------------
CREATE OR REPLACE FUNCTION private.subscription_validate()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_target text;
BEGIN
  IF NEW.owner_type = 'user' AND NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = NEW.owner_id) THEN
    RAISE EXCEPTION 'Unknown user owner'; END IF;
  IF NEW.owner_type = 'workspace' AND NOT EXISTS (SELECT 1 FROM public.workspaces WHERE id = NEW.owner_id) THEN
    RAISE EXCEPTION 'Unknown workspace owner'; END IF;
  SELECT target_type INTO v_target FROM public.plans WHERE id = NEW.plan_id;
  IF v_target IS DISTINCT FROM NEW.owner_type THEN RAISE EXCEPTION 'Plan % cannot be attached to a % owner', NEW.plan_id, NEW.owner_type; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER subscriptions_validate BEFORE INSERT OR UPDATE OF owner_type, owner_id, plan_id ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION private.subscription_validate();

CREATE OR REPLACE FUNCTION private.subscription_sync_plan()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_plan text; v_tier text;
BEGIN
  IF TG_OP = 'DELETE' OR NEW.status NOT IN ('active','trialing','past_due') THEN v_plan := 'free'; ELSE v_plan := NEW.plan_id; END IF;
  SELECT tier INTO v_tier FROM public.plans WHERE id = v_plan;
  IF coalesce(NEW.owner_type, OLD.owner_type) = 'workspace' THEN
    UPDATE public.workspaces SET plan_id = v_plan, plan = v_tier WHERE id = coalesce(NEW.owner_id, OLD.owner_id);
  ELSE
    UPDATE public.workspaces SET plan_id = v_plan, plan = v_tier
     WHERE type = 'personal' AND created_by = coalesce(NEW.owner_id, OLD.owner_id);
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;
CREATE TRIGGER subscriptions_sync_plan AFTER INSERT OR UPDATE OF status, plan_id OR DELETE ON public.subscriptions
  FOR EACH ROW EXECUTE FUNCTION private.subscription_sync_plan();

-- 8.4 Telemetry + activity feed ----------------------------------------------
CREATE OR REPLACE FUNCTION private.log_telemetry()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_type text := TG_ARGV[0]; v_since timestamptz; v_dur bigint;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;
  SELECT max(created_at) INTO v_since FROM public.workspace_telemetry_events
   WHERE entity_type = v_type AND entity_id = NEW.id AND to_stage = OLD.status;
  v_dur := extract(epoch FROM (now() - coalesce(v_since, OLD.created_at)))::bigint;
  INSERT INTO public.workspace_telemetry_events (workspace_id, entity_type, entity_id, event_type, from_stage, to_stage, duration_seconds)
  VALUES (NEW.workspace_id, v_type, NEW.id, 'stage_transition', OLD.status, NEW.status, v_dur);
  IF NEW.status IN ('completed','Done','published','deployed') THEN
    INSERT INTO public.workspace_telemetry_events (workspace_id, entity_type, entity_id, event_type, to_stage)
    VALUES (NEW.workspace_id, v_type, NEW.id, 'milestone_completed', NEW.status);
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER projects_telemetry     AFTER UPDATE OF status ON public.projects     FOR EACH ROW EXECUTE FUNCTION private.log_telemetry('project');
CREATE TRIGGER deliverables_telemetry AFTER UPDATE OF status ON public.deliverables FOR EACH ROW EXECUTE FUNCTION private.log_telemetry('deliverable');
CREATE TRIGGER campaigns_telemetry    AFTER UPDATE OF status ON public.campaigns    FOR EACH ROW EXECUTE FUNCTION private.log_telemetry('campaign');
CREATE TRIGGER assets_telemetry       AFTER UPDATE OF status ON public.assets       FOR EACH ROW EXECUTE FUNCTION private.log_telemetry('asset');

CREATE OR REPLACE FUNCTION private.log_activity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_actor uuid := coalesce((SELECT auth.uid()), (to_jsonb(NEW) ->> 'created_by')::uuid);
        v_verb text; v_label text := TG_ARGV[0]; v_title text := to_jsonb(NEW) ->> 'title';
BEGIN
  IF v_actor IS NULL THEN RETURN NEW; END IF;           -- service-role/system writes are not user activity
  IF TG_OP = 'INSERT' THEN v_verb := 'created';
  ELSIF to_jsonb(NEW) ->> 'status' IS NOT DISTINCT FROM to_jsonb(OLD) ->> 'status' THEN RETURN NEW;
  ELSIF to_jsonb(NEW) ->> 'status' = 'Done' THEN v_verb := 'delivered';
  ELSIF to_jsonb(NEW) ->> 'status' IN ('deployed','published') THEN v_verb := 'deployed';
  ELSE v_verb := 'updated'; END IF;
  INSERT INTO public.activity_feed (workspace_id, actor_id, entity_type, entity_id, verb, summary)
  VALUES (NEW.workspace_id, v_actor, v_label, NEW.id, v_verb,
          initcap(v_label) || ' "' || left(coalesce(v_title, ''), 80) || '" ' || v_verb
            || CASE WHEN v_verb = 'updated' THEN ' to ' || (to_jsonb(NEW) ->> 'status') ELSE '' END);
  RETURN NEW;
END $$;
CREATE TRIGGER projects_activity     AFTER INSERT OR UPDATE OF status ON public.projects      FOR EACH ROW EXECUTE FUNCTION private.log_activity('project');
CREATE TRIGGER deliverables_activity AFTER INSERT OR UPDATE OF status ON public.deliverables  FOR EACH ROW EXECUTE FUNCTION private.log_activity('deliverable');
CREATE TRIGGER assets_activity       AFTER INSERT OR UPDATE OF status ON public.assets        FOR EACH ROW EXECUTE FUNCTION private.log_activity('asset');
CREATE TRIGGER campaigns_activity    AFTER INSERT OR UPDATE OF status ON public.campaigns     FOR EACH ROW EXECUTE FUNCTION private.log_activity('campaign');
CREATE TRIGGER content_posts_activity AFTER INSERT OR UPDATE OF status ON public.content_posts FOR EACH ROW EXECUTE FUNCTION private.log_activity('post');

-- 8.5 Notifications -----------------------------------------------------------
CREATE OR REPLACE FUNCTION private.notify_deliverable()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.status = 'In Review' AND OLD.status <> 'In Review' THEN
    INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
    SELECT m.user_id, NEW.workspace_id, 'deliverable_review_ready', 'Ready for your review: ' || NEW.title,
           'A deliverable is waiting for your feedback.', '/review/' || NEW.id
    FROM public.workspace_members m
    WHERE m.workspace_id = NEW.workspace_id AND m.role = 'client_reviewer' AND m.client_id = NEW.client_id;
  ELSIF OLD.status = 'In Review' AND (NEW.status IN ('Done','Doing') OR NEW.review_feedback IS DISTINCT FROM OLD.review_feedback) THEN
    INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
    SELECT m.user_id, NEW.workspace_id, 'review_feedback_posted',
           CASE NEW.status WHEN 'Done' THEN 'Approved: ' WHEN 'Doing' THEN 'Changes requested: ' ELSE 'New feedback: ' END || NEW.title,
           coalesce(left(NEW.review_feedback, 200), 'Open the deliverable to see details.'),
           '/workspaces/' || NEW.workspace_id || '/deliverables/' || NEW.id
    FROM public.workspace_members m
    WHERE m.workspace_id = NEW.workspace_id AND m.role IN ('owner','admin') AND m.user_id <> coalesce((SELECT auth.uid()), '00000000-0000-0000-0000-000000000000'::uuid);
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER deliverables_notify AFTER UPDATE OF status, review_feedback ON public.deliverables
  FOR EACH ROW EXECUTE FUNCTION private.notify_deliverable();

-- Inquiries: derive tenant from the listing, throttle spam, notify seller
CREATE OR REPLACE FUNCTION private.inquiry_before_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  SELECT workspace_id INTO NEW.workspace_id FROM public.marketplace_listings WHERE id = NEW.listing_id AND is_published;
  IF NEW.workspace_id IS NULL THEN RAISE EXCEPTION 'Listing not found' USING ERRCODE = 'no_data_found'; END IF;
  NEW.buyer_user_id := (SELECT auth.uid());   -- never trust a client-supplied identity
  NEW.status := 'unread';
  IF (SELECT count(*) FROM public.marketplace_inquiries
       WHERE buyer_email = NEW.buyer_email AND created_at > now() - interval '1 hour') >= 5 THEN
    RAISE EXCEPTION 'Too many inquiries, try again later' USING ERRCODE = 'too_many_connections';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER inquiries_before_insert BEFORE INSERT ON public.marketplace_inquiries
  FOR EACH ROW EXECUTE FUNCTION private.inquiry_before_insert();
CREATE INDEX inquiries_email_time_idx ON public.marketplace_inquiries (buyer_email, created_at DESC);

CREATE OR REPLACE FUNCTION private.inquiry_after_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
  SELECT DISTINCT u, NEW.workspace_id, 'inquiry_received', 'New inquiry: ' || NEW.subject, left(NEW.message, 200),
         '/workspaces/' || NEW.workspace_id || '/inquiries/' || NEW.id
  FROM (SELECT l.seller_id AS u FROM public.marketplace_listings l WHERE l.id = NEW.listing_id
        UNION SELECT m.user_id FROM public.workspace_members m WHERE m.workspace_id = NEW.workspace_id AND m.role IN ('owner','admin')) s;
  RETURN NEW;
END $$;
CREATE TRIGGER inquiries_after_insert AFTER INSERT ON public.marketplace_inquiries
  FOR EACH ROW EXECUTE FUNCTION private.inquiry_after_insert();

CREATE OR REPLACE FUNCTION private.notify_publish_failure()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.notifications (user_id, workspace_id, type, title, body, action_url)
  SELECT m.user_id, NEW.workspace_id, 'system_alert', 'Publishing failed on ' || NEW.channel,
         coalesce(left(NEW.error_message, 200), 'The scheduled post could not be published.'), '/workspaces/' || NEW.workspace_id || '/market/calendar'
  FROM public.workspace_members m WHERE m.workspace_id = NEW.workspace_id AND m.role IN ('owner','admin');
  RETURN NEW;
END $$;
CREATE TRIGGER publishing_jobs_notify AFTER UPDATE OF status ON public.publishing_jobs
  FOR EACH ROW WHEN (NEW.status = 'failed' AND OLD.status <> 'failed') EXECUTE FUNCTION private.notify_publish_failure();

-- 8.6 LEARN <-> CREATE bridge -----------------------------------------------
CREATE OR REPLACE FUNCTION private.unlock_skill_on_lesson()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.entity_type = 'lesson' THEN
    INSERT INTO public.user_skills (user_id, skill_id)
    SELECT NEW.user_id, l.associated_skill_id FROM public.lessons l
    WHERE l.id = NEW.entity_id AND l.associated_skill_id IS NOT NULL
    ON CONFLICT (user_id, skill_id) DO NOTHING;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER user_progress_unlock AFTER INSERT ON public.user_progress
  FOR EACH ROW EXECUTE FUNCTION private.unlock_skill_on_lesson();

-- Completing a brief-based project proves its skills for the creator + assignees
CREATE OR REPLACE FUNCTION private.prove_skills_on_completion()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.brief_id IS NULL THEN RETURN NEW; END IF;
  INSERT INTO public.proven_skills (user_id, skill_id, project_id, proof_summary)
  SELECT p.uid, s.id, NEW.id, 'Completed project: ' || NEW.title
  FROM (SELECT NEW.created_by AS uid WHERE NEW.created_by IS NOT NULL
        UNION SELECT user_id FROM public.project_assignees WHERE project_id = NEW.id) p
  JOIN public.workspace_members m ON m.workspace_id = NEW.workspace_id AND m.user_id = p.uid
  CROSS JOIN LATERAL (SELECT sk.id FROM public.briefs b JOIN public.skills sk ON sk.id = ANY (b.skills_unlocked)
                      WHERE b.id = NEW.brief_id) s
  ON CONFLICT (user_id, skill_id, project_id) DO NOTHING;

  INSERT INTO public.user_skills (user_id, skill_id, proven_in_studio)
  SELECT ps.user_id, ps.skill_id, true FROM public.proven_skills ps WHERE ps.project_id = NEW.id
  ON CONFLICT (user_id, skill_id) DO UPDATE SET proven_in_studio = true;
  RETURN NEW;
END $$;
CREATE TRIGGER projects_prove_skills AFTER UPDATE OF status ON public.projects
  FOR EACH ROW WHEN (NEW.status = 'completed' AND OLD.status <> 'completed') EXECUTE FUNCTION private.prove_skills_on_completion();

-- 8.7 Publishing queue ---------------------------------------------------------
CREATE OR REPLACE FUNCTION private.enqueue_publishing()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NEW.status = 'scheduled' AND (TG_OP = 'INSERT' OR OLD.status <> 'scheduled'
        OR OLD.scheduled_date <> NEW.scheduled_date OR OLD.scheduled_time IS DISTINCT FROM NEW.scheduled_time) THEN
    DELETE FROM public.publishing_jobs WHERE content_post_id = NEW.id AND status = 'queued';
    IF private.entitlement(NEW.workspace_id, 'auto_publishing') = 1
       AND EXISTS (SELECT 1 FROM public.channel_connections
                   WHERE workspace_id = NEW.workspace_id AND channel = NEW.channel AND status = 'connected') THEN
      INSERT INTO public.publishing_jobs (workspace_id, content_post_id, channel, scheduled_for)
      VALUES (NEW.workspace_id, NEW.id, NEW.channel,
              ((NEW.scheduled_date + coalesce(NEW.scheduled_time, time '09:00')) AT TIME ZONE 'UTC'))
      ON CONFLICT DO NOTHING;
    END IF;
  ELSIF TG_OP = 'UPDATE' AND OLD.status = 'scheduled' AND NEW.status <> 'scheduled' AND NEW.status <> 'published' THEN
    DELETE FROM public.publishing_jobs WHERE content_post_id = NEW.id AND status = 'queued';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER content_posts_enqueue AFTER INSERT OR UPDATE OF status, scheduled_date, scheduled_time ON public.content_posts
  FOR EACH ROW EXECUTE FUNCTION private.enqueue_publishing();

-- Worker API (service_role only): claim with SKIP LOCKED, complete with exponential backoff
CREATE OR REPLACE FUNCTION public.claim_publishing_jobs(p_batch INT DEFAULT 10)
RETURNS SETOF public.publishing_jobs LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.publishing_jobs j SET status = 'processing', locked_at = now()
  WHERE j.id IN (
    SELECT id FROM public.publishing_jobs
    WHERE (status = 'queued' AND scheduled_for <= now())
       OR (status = 'processing' AND locked_at < now() - interval '10 minutes')   -- crashed worker recovery
    ORDER BY scheduled_for LIMIT p_batch FOR UPDATE SKIP LOCKED)
  RETURNING j.*;
$$;

CREATE OR REPLACE FUNCTION public.complete_publishing_job(p_job_id UUID, p_success BOOLEAN, p_error TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE j public.publishing_jobs; v_delays interval[] := ARRAY[interval '30 seconds', interval '5 minutes', interval '30 minutes'];
BEGIN
  SELECT * INTO j FROM public.publishing_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF p_success THEN
    UPDATE public.publishing_jobs SET status = 'published', executed_at = now(), locked_at = NULL, error_message = NULL WHERE id = j.id;
    UPDATE public.content_posts SET status = 'published' WHERE id = j.content_post_id AND workspace_id = j.workspace_id;
    INSERT INTO public.usage_records (owner_type, owner_id, posts_published_this_month) VALUES ('workspace', j.workspace_id, 1)
      ON CONFLICT (owner_type, owner_id) DO UPDATE SET posts_published_this_month = public.usage_records.posts_published_this_month + 1;
  ELSIF j.retry_count < 3 THEN   -- initial attempt + 3 retries at 30s, 5m, 30m
    UPDATE public.publishing_jobs SET status = 'queued', retry_count = j.retry_count + 1, locked_at = NULL,
           error_message = left(p_error, 1000), scheduled_for = now() + v_delays[j.retry_count + 1] WHERE id = j.id;
  ELSE
    UPDATE public.publishing_jobs SET status = 'failed', executed_at = now(), locked_at = NULL, error_message = left(p_error, 1000) WHERE id = j.id;
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.claim_publishing_jobs(int), public.complete_publishing_job(uuid, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_publishing_jobs(int), public.complete_publishing_job(uuid, boolean, text) TO service_role;

-- 8.8 Loopback insights (nightly) ----------------------------------------------
CREATE OR REPLACE FUNCTION private.compute_loopback_insights()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  -- Rule 1: deliverables stuck In Review > 5 days
  INSERT INTO public.loopback_insights (workspace_id, insight_type, title, evidence_text, target_department, action_route, action_label, severity)
  SELECT d.workspace_id, 'operational_bottleneck', 'Client reviews are stalling',
         count(*) || ' deliverable(s) have been In Review for more than 5 days.', 'manage',
         '/manage/deliverables?status=in-review', 'Open review queue',
         CASE WHEN count(*) >= 3 THEN 'critical' ELSE 'warning' END
  FROM public.deliverables d
  WHERE d.status = 'In Review' AND d.deleted_at IS NULL AND d.updated_at < now() - interval '5 days'
    AND NOT EXISTS (SELECT 1 FROM public.loopback_insights i WHERE i.workspace_id = d.workspace_id
                    AND i.title = 'Client reviews are stalling' AND NOT i.is_resolved)
  GROUP BY d.workspace_id;
  UPDATE public.loopback_insights i SET is_resolved = true, resolved_at = now()
   WHERE i.title = 'Client reviews are stalling' AND NOT i.is_resolved
     AND NOT EXISTS (SELECT 1 FROM public.deliverables d WHERE d.workspace_id = i.workspace_id AND d.status = 'In Review'
                     AND d.deleted_at IS NULL AND d.updated_at < now() - interval '5 days');

  -- Rule 2: connected channel but nothing scheduled/published in 14 days
  INSERT INTO public.loopback_insights (workspace_id, insight_type, title, evidence_text, target_department, action_route, action_label, severity)
  SELECT c.workspace_id, 'distribution_cadence', 'Your publishing cadence has gone quiet',
         'No posts were scheduled or published in the last 14 days.', 'market', '/market/calendar', 'Plan content', 'info'
  FROM (SELECT DISTINCT workspace_id FROM public.channel_connections WHERE status = 'connected') c
  WHERE NOT EXISTS (SELECT 1 FROM public.content_posts p WHERE p.workspace_id = c.workspace_id
                    AND p.scheduled_date >= current_date - 14 AND p.status IN ('scheduled','published'))
    AND NOT EXISTS (SELECT 1 FROM public.loopback_insights i WHERE i.workspace_id = c.workspace_id
                    AND i.title = 'Your publishing cadence has gone quiet' AND NOT i.is_resolved);
END $$;

-- 8.9 usage_records is polymorphic (no FK), so clean it up with the workspace
CREATE OR REPLACE FUNCTION private.workspace_cleanup_usage()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  DELETE FROM public.usage_records WHERE owner_type = 'workspace' AND owner_id = OLD.id;
  RETURN OLD;
END $$;
CREATE TRIGGER workspaces_cleanup_usage AFTER DELETE ON public.workspaces
  FOR EACH ROW EXECUTE FUNCTION private.workspace_cleanup_usage();
