-- =====================================================================
-- MOTIF v2.1 :: 04 CREATE / MARKET / MANAGE (tenant-scoped, composite FKs)
-- =====================================================================

-- MANAGE: clients first (members/deliverables reference it) -------------------
CREATE TABLE public.clients (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    industry TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('active', 'lead', 'archived')),
    contact_name TEXT,
    contact_email TEXT NOT NULL,
    notes TEXT,
    deleted_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT clients_id_workspace_uk UNIQUE (id, workspace_id)
);

-- Tenant-safe reviewer scope: a reviewer's client MUST belong to the same workspace.
-- MATCH SIMPLE skips the check when client_id is NULL (non-reviewer roles).
ALTER TABLE public.workspace_members
    ADD CONSTRAINT members_client_tenant_fk FOREIGN KEY (client_id, workspace_id)
    REFERENCES public.clients(id, workspace_id) ON DELETE CASCADE;
ALTER TABLE public.workspace_invitations
    ADD CONSTRAINT invitations_client_tenant_fk FOREIGN KEY (client_id, workspace_id)
    REFERENCES public.clients(id, workspace_id) ON DELETE CASCADE;

CREATE TABLE public.client_financials (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    client_id UUID NOT NULL UNIQUE,
    monthly_retainer_cents BIGINT NOT NULL DEFAULT 0 CHECK (monthly_retainer_cents >= 0),
    currency TEXT NOT NULL DEFAULT 'USD',
    billing_cycle TEXT NOT NULL DEFAULT 'monthly' CHECK (billing_cycle IN ('monthly', 'quarterly', 'milestone')),
    payment_terms_days INT NOT NULL DEFAULT 30,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT client_financials_tenant_fk FOREIGN KEY (client_id, workspace_id)
        REFERENCES public.clients(id, workspace_id) ON DELETE CASCADE
);

-- CREATE ---------------------------------------------------------------------
CREATE TABLE public.projects (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    brief_id TEXT REFERENCES public.briefs(id) ON DELETE SET NULL,
    title TEXT NOT NULL,
    client_name TEXT NOT NULL DEFAULT 'Independent Production',
    summary TEXT,
    status TEXT NOT NULL CHECK (status IN ('draft', 'in_progress', 'review', 'completed')),
    tags TEXT[] NOT NULL DEFAULT '{}',
    is_portfolio_item BOOLEAN NOT NULL DEFAULT false,
    created_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    deleted_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT projects_id_workspace_uk UNIQUE (id, workspace_id)
);

CREATE TABLE public.project_assignees (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    project_id UUID NOT NULL,
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    assigned_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT project_assignees_tenant_fk FOREIGN KEY (project_id, workspace_id)
        REFERENCES public.projects(id, workspace_id) ON DELETE CASCADE,
    UNIQUE (project_id, user_id)
);

CREATE TABLE public.project_checklist_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    project_id UUID NOT NULL,
    brief_deliverable_id TEXT REFERENCES public.brief_deliverables(id) ON DELETE SET NULL,
    title TEXT NOT NULL,
    is_completed BOOLEAN NOT NULL DEFAULT false,
    completed_at TIMESTAMPTZ,
    sort_order INT NOT NULL DEFAULT 0,
    CONSTRAINT checklist_project_tenant_fk FOREIGN KEY (project_id, workspace_id)
        REFERENCES public.projects(id, workspace_id) ON DELETE CASCADE
);

CREATE TABLE public.assets (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    project_id UUID NOT NULL,
    title TEXT NOT NULL,
    type TEXT NOT NULL CHECK (type IN ('identity', 'graphic', 'copy', 'template', 'moodboard', 'document', 'video')),
    file_format TEXT NOT NULL,
    file_size_bytes BIGINT NOT NULL DEFAULT 0 CHECK (file_size_bytes >= 0),
    storage_path TEXT NOT NULL,
    preview_url TEXT,
    status TEXT NOT NULL CHECK (status IN ('draft', 'ready', 'deployed', 'archived')),
    created_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    deleted_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT assets_project_tenant_fk FOREIGN KEY (project_id, workspace_id)
        REFERENCES public.projects(id, workspace_id) ON DELETE CASCADE,
    CONSTRAINT assets_id_workspace_uk UNIQUE (id, workspace_id),
    -- storage path must start with the owning workspace id (ties bytes to tenant)
    CONSTRAINT assets_storage_path_tenant_ck CHECK (storage_path LIKE workspace_id::text || '/%')
);

CREATE TABLE public.asset_handoffs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    asset_id UUID NOT NULL,
    from_department TEXT NOT NULL DEFAULT 'create',
    to_department TEXT NOT NULL CHECK (to_department IN ('market', 'manage')),
    notes TEXT,
    status TEXT NOT NULL CHECK (status IN ('pending', 'accepted', 'deployed')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT handoff_asset_tenant_fk FOREIGN KEY (asset_id, workspace_id)
        REFERENCES public.assets(id, workspace_id) ON DELETE CASCADE
);

-- MARKET ---------------------------------------------------------------------
CREATE TABLE public.channel_connections (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    channel TEXT NOT NULL CHECK (channel IN ('Instagram', 'Pinterest', 'Newsletter', 'LinkedIn', 'YouTube', 'Website')),
    name TEXT NOT NULL,
    handle_or_url TEXT,
    status TEXT NOT NULL CHECK (status IN ('connected', 'disconnected', 'demo_handoff_ready', 'unavailable')),
    notes TEXT,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (workspace_id, channel),
    CONSTRAINT channel_connections_id_workspace_uk UNIQUE (id, workspace_id)
);

-- Encrypted OAuth secrets: private schema => invisible to PostgREST (spec 7)
CREATE TABLE private.channel_connection_secrets (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    channel_connection_id UUID NOT NULL UNIQUE REFERENCES public.channel_connections(id) ON DELETE CASCADE,
    encrypted_access_token BYTEA,
    encrypted_refresh_token BYTEA,
    iv BYTEA NOT NULL,
    key_id TEXT NOT NULL DEFAULT 'v1',
    token_expires_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);
REVOKE ALL ON private.channel_connection_secrets FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.channel_connection_secrets TO service_role;

CREATE TABLE public.campaigns (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    channel TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('draft', 'planned', 'live', 'completed')),
    date_notice TEXT,
    reach_estimate TEXT,
    deleted_at TIMESTAMPTZ,   -- spec 4.1: campaigns are soft-deleted
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT campaigns_id_workspace_uk UNIQUE (id, workspace_id)
);

CREATE TABLE public.content_posts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    campaign_id UUID,
    title TEXT NOT NULL,
    caption TEXT,
    channel TEXT NOT NULL CHECK (channel IN ('Instagram', 'Pinterest', 'Newsletter', 'LinkedIn', 'YouTube', 'Website')),
    scheduled_date DATE NOT NULL,
    scheduled_time TIME,
    status TEXT NOT NULL CHECK (status IN ('idea', 'in_review', 'scheduled', 'published')),
    created_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT content_posts_id_workspace_uk UNIQUE (id, workspace_id),
    CONSTRAINT content_campaign_tenant_fk FOREIGN KEY (campaign_id, workspace_id)
        REFERENCES public.campaigns(id, workspace_id) ON DELETE SET NULL (campaign_id)
);

CREATE TABLE public.publishing_jobs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    content_post_id UUID NOT NULL,
    channel TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'processing', 'published', 'failed')),
    error_message TEXT,
    retry_count INT NOT NULL DEFAULT 0 CHECK (retry_count BETWEEN 0 AND 3),
    scheduled_for TIMESTAMPTZ NOT NULL,
    executed_at TIMESTAMPTZ,
    locked_at TIMESTAMPTZ,   -- v2.1 addition: worker lease for crash recovery
    CONSTRAINT publishing_jobs_post_tenant_fk FOREIGN KEY (content_post_id, workspace_id)
        REFERENCES public.content_posts(id, workspace_id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX publishing_jobs_one_live_per_post ON public.publishing_jobs (content_post_id)
    WHERE status IN ('queued', 'processing');

CREATE TABLE public.marketplace_listings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    seller_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
    title TEXT NOT NULL,
    slug TEXT NOT NULL UNIQUE,
    tagline TEXT NOT NULL,
    description TEXT NOT NULL,
    category TEXT NOT NULL CHECK (category IN ('type', 'zine', 'template', 'preset', 'service')),
    price_cents INT NOT NULL DEFAULT 0 CHECK (price_cents >= 0),
    currency TEXT NOT NULL DEFAULT 'USD',
    external_checkout_url TEXT,
    preview_image_url TEXT,
    is_published BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT listings_id_workspace_uk UNIQUE (id, workspace_id)
);

CREATE TABLE public.marketplace_inquiries (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    listing_id UUID NOT NULL,
    workspace_id UUID NOT NULL,   -- filled by trigger from the listing (cannot be spoofed)
    buyer_email TEXT NOT NULL CHECK (buyer_email = lower(buyer_email) AND buyer_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
    buyer_user_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    subject TEXT NOT NULL CHECK (char_length(subject) BETWEEN 1 AND 200),
    message TEXT NOT NULL CHECK (char_length(message) BETWEEN 1 AND 4000),
    status TEXT NOT NULL DEFAULT 'unread' CHECK (status IN ('unread', 'replied', 'closed')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT inquiries_listing_tenant_fk FOREIGN KEY (listing_id, workspace_id)
        REFERENCES public.marketplace_listings(id, workspace_id) ON DELETE CASCADE
);

-- MANAGE: deliverables --------------------------------------------------------
CREATE TABLE public.deliverables (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL,
    client_id UUID NOT NULL,
    project_id UUID,
    title TEXT NOT NULL,
    client_name TEXT NOT NULL,
    scope_tag TEXT,
    status TEXT NOT NULL CHECK (status IN ('Queued', 'Doing', 'In Review', 'Done')),
    due_date DATE,
    sort_order INT NOT NULL DEFAULT 0,
    review_feedback TEXT,
    deleted_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT deliverables_client_tenant_fk FOREIGN KEY (client_id, workspace_id)
        REFERENCES public.clients(id, workspace_id) ON DELETE CASCADE,
    CONSTRAINT deliverables_project_tenant_fk FOREIGN KEY (project_id, workspace_id)
        REFERENCES public.projects(id, workspace_id) ON DELETE SET NULL (project_id),
    CONSTRAINT deliverables_id_workspace_uk UNIQUE (id, workspace_id)
);
