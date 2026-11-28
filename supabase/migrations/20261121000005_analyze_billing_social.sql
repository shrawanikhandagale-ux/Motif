-- =====================================================================
-- MOTIF v2.1 :: 05 ANALYZE, billing, social, moderation, notifications
-- High-volume append-only logs are range-partitioned by month.
-- =====================================================================
CREATE TABLE public.proven_skills (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    skill_id TEXT NOT NULL REFERENCES public.skills(id) ON DELETE CASCADE,
    project_id UUID NOT NULL REFERENCES public.projects(id) ON DELETE CASCADE,
    deliverable_id UUID REFERENCES public.deliverables(id) ON DELETE SET NULL,
    proof_summary TEXT,
    verified_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (user_id, skill_id, project_id)
);

CREATE TABLE public.workspace_telemetry_events (
    id UUID NOT NULL DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    entity_type TEXT NOT NULL CHECK (entity_type IN ('project', 'deliverable', 'campaign', 'asset')),
    entity_id UUID NOT NULL,
    event_type TEXT NOT NULL CHECK (event_type IN ('stage_transition', 'milestone_completed', 'bottleneck_alert')),
    from_stage TEXT,
    to_stage TEXT,
    duration_seconds BIGINT,
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE TABLE public.workspace_telemetry_events_default PARTITION OF public.workspace_telemetry_events DEFAULT;

CREATE TABLE public.loopback_insights (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    insight_type TEXT NOT NULL CHECK (insight_type IN ('operational_bottleneck', 'skill_execution_gap', 'distribution_cadence')),
    title TEXT NOT NULL,
    evidence_text TEXT NOT NULL,
    target_department TEXT NOT NULL CHECK (target_department IN ('learn', 'create', 'market', 'manage')),
    action_route TEXT NOT NULL,
    action_label TEXT NOT NULL,
    severity TEXT NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
    is_resolved BOOLEAN NOT NULL DEFAULT false,
    calculated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    resolved_at TIMESTAMPTZ
);

-- Subscriptions / usage ------------------------------------------------------
CREATE TABLE public.subscriptions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_type TEXT NOT NULL CHECK (owner_type IN ('user', 'workspace')),
    owner_id UUID NOT NULL,   -- profiles.id OR workspaces.id (validated by trigger)
    plan_id TEXT NOT NULL REFERENCES public.plans(id) ON DELETE RESTRICT,
    provider TEXT NOT NULL DEFAULT 'stripe',
    provider_customer_id TEXT NOT NULL,
    provider_subscription_id TEXT NOT NULL UNIQUE,
    status TEXT NOT NULL CHECK (status IN ('active', 'trialing', 'past_due', 'canceled', 'unpaid')),
    current_period_start TIMESTAMPTZ NOT NULL,
    current_period_end TIMESTAMPTZ NOT NULL,
    cancel_at_period_end BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);
-- One live subscription per owner
CREATE UNIQUE INDEX subscriptions_one_live_per_owner ON public.subscriptions (owner_type, owner_id)
    WHERE status IN ('active', 'trialing', 'past_due');

CREATE TABLE public.usage_records (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_type TEXT NOT NULL CHECK (owner_type IN ('user', 'workspace')),
    owner_id UUID NOT NULL,
    storage_bytes_used BIGINT NOT NULL DEFAULT 0 CHECK (storage_bytes_used >= 0),
    active_seats_count INT NOT NULL DEFAULT 1,
    posts_published_this_month INT NOT NULL DEFAULT 0,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (owner_type, owner_id)
);

CREATE TABLE public.billing_webhook_events (
    id TEXT PRIMARY KEY,   -- provider event id (idempotency key)
    provider TEXT NOT NULL,
    event_type TEXT NOT NULL,
    payload JSONB NOT NULL,
    processed_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    status TEXT NOT NULL DEFAULT 'processed' CHECK (status IN ('processed', 'failed', 'ignored'))
);

-- Social / moderation ----------------------------------------------------------
CREATE TABLE public.user_follows (
    follower_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    following_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    PRIMARY KEY (follower_id, following_id),
    CHECK (follower_id <> following_id)
);

CREATE TABLE public.user_blocks (
    blocker_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    blocked_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    PRIMARY KEY (blocker_id, blocked_id),
    CHECK (blocker_id <> blocked_id)
);

CREATE TABLE public.abuse_reports (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    reporter_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    target_type TEXT NOT NULL CHECK (target_type IN ('profile', 'listing', 'project')),
    target_id UUID NOT NULL,
    reason TEXT NOT NULL CHECK (reason IN ('copyright', 'spam', 'harassment', 'inappropriate')),
    details TEXT CHECK (char_length(details) <= 2000),
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'investigating', 'resolved', 'dismissed')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

-- Not in the spec's 40-row RLS matrix, but defined in its DDL: platform-admin only.
CREATE TABLE public.admin_audit_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    admin_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
    target_entity TEXT NOT NULL,
    entity_id UUID NOT NULL,
    action TEXT NOT NULL,
    reason TEXT NOT NULL,
    ip_address INET,
    metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.notifications (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    workspace_id UUID REFERENCES public.workspaces(id) ON DELETE CASCADE,
    type TEXT NOT NULL CHECK (type IN ('invite_received', 'deliverable_review_ready', 'review_feedback_posted', 'inquiry_received', 'system_alert')),
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    action_url TEXT NOT NULL,
    is_read BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.activity_feed (
    id UUID NOT NULL DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    actor_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    entity_type TEXT NOT NULL,
    entity_id UUID NOT NULL,
    verb TEXT NOT NULL CHECK (verb IN ('created', 'updated', 'commented', 'deployed', 'delivered')),
    summary TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE TABLE public.activity_feed_default PARTITION OF public.activity_feed DEFAULT;

-- Partition management ---------------------------------------------------------
CREATE OR REPLACE FUNCTION private.ensure_monthly_partitions(parent regclass, months_ahead int DEFAULT 3)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  m date; nm text; parent_name text := (SELECT relname FROM pg_class WHERE oid = parent);
BEGIN
  FOR i IN -1..months_ahead LOOP
    m := (date_trunc('month', timezone('utc', now())) + make_interval(months => i))::date;
    nm := format('%s_y%sm%s', parent_name, to_char(m, 'YYYY'), to_char(m, 'MM'));
    IF to_regclass(format('public.%I', nm)) IS NULL THEN
      BEGIN
        EXECUTE format('CREATE TABLE public.%I PARTITION OF %s FOR VALUES FROM (%L) TO (%L)',
                       nm, parent, m, (m + interval '1 month')::date);
      EXCEPTION WHEN check_violation THEN
        -- default partition already holds rows for this month; leave them there
        RAISE NOTICE 'skipped % (rows already in default partition)', nm;
      END;
    END IF;
  END LOOP;
END $$;

-- Retention: drop whole partitions older than N months (spec: "Retention purge only")
CREATE OR REPLACE FUNCTION private.purge_old_partitions(parent regclass, keep_months int)
RETURNS int LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE r record; dropped int := 0; cutoff date := (date_trunc('month', timezone('utc', now())) - make_interval(months => keep_months))::date;
BEGIN
  FOR r IN
    SELECT c.relname,
           to_date(substring(c.relname from '_y(\d{4}m\d{2})$'), 'YYYY"m"MM') AS month_start
    FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
    WHERE i.inhparent = parent AND c.relname ~ '_y\d{4}m\d{2}$'
  LOOP
    IF r.month_start < cutoff THEN
      EXECUTE format('DROP TABLE public.%I', r.relname);
      dropped := dropped + 1;
    END IF;
  END LOOP;
  RETURN dropped;
END $$;

SELECT private.ensure_monthly_partitions('public.workspace_telemetry_events'::regclass, 3);
SELECT private.ensure_monthly_partitions('public.activity_feed'::regclass, 3);
