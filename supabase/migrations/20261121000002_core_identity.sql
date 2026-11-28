-- =====================================================================
-- MOTIF v2.1 :: 02 Identity, workspaces, members, invitations, plan catalog
-- (plans live here because workspaces.plan_id references them)
-- =====================================================================
CREATE TABLE public.plans (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    tier TEXT NOT NULL CHECK (tier IN ('free', 'pro', 'studio')),   -- maps to workspaces.plan
    target_type TEXT NOT NULL CHECK (target_type IN ('user', 'workspace')),
    price_cents INT NOT NULL DEFAULT 0,
    currency TEXT NOT NULL DEFAULT 'USD',
    billing_interval TEXT NOT NULL CHECK (billing_interval IN ('month', 'year')),
    stripe_price_id TEXT UNIQUE,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.feature_entitlements (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    plan_id TEXT NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
    feature_key TEXT NOT NULL,
    entitlement_value BIGINT NOT NULL,   -- numeric cap, 1/0 flag, or -1 = unlimited
    UNIQUE(plan_id, feature_key)
);

CREATE TABLE public.profiles (
    id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    email TEXT NOT NULL UNIQUE CHECK (email = lower(email)),
    full_name TEXT NOT NULL,
    handle TEXT NOT NULL UNIQUE CHECK (handle ~ '^[a-z0-9_]{3,30}$'),
    bio TEXT CHECK (char_length(bio) <= 500),
    avatar_url TEXT,
    website TEXT,
    is_public BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.workspaces (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL CHECK (char_length(name) BETWEEN 1 AND 80),
    slug TEXT NOT NULL UNIQUE CHECK (slug ~ '^[a-z0-9-]{3,48}$'),
    type TEXT NOT NULL CHECK (type IN ('personal', 'studio')),
    plan TEXT NOT NULL DEFAULT 'free' CHECK (plan IN ('free', 'pro', 'studio')),
    plan_id TEXT NOT NULL DEFAULT 'free' REFERENCES public.plans(id),   -- v2.1 addition: exact plan for entitlements
    logo_url TEXT,
    created_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);
-- Personal Workspace Invariant: at most one personal workspace per user
CREATE UNIQUE INDEX workspaces_one_personal_per_user ON public.workspaces (created_by) WHERE type = 'personal';

CREATE TABLE public.workspace_members (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    role TEXT NOT NULL CHECK (role IN ('owner', 'admin', 'member', 'collaborator', 'client_reviewer')),
    client_id UUID,   -- composite FK to clients added in migration 04
    joined_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (workspace_id, user_id),
    CONSTRAINT members_client_scope_ck CHECK ((role = 'client_reviewer') = (client_id IS NOT NULL))
);

CREATE TABLE public.workspace_invitations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES public.workspaces(id) ON DELETE CASCADE,
    email TEXT NOT NULL CHECK (email = lower(email)),
    role TEXT NOT NULL CHECK (role IN ('admin', 'member', 'collaborator', 'client_reviewer')),
    client_id UUID,
    token_hash TEXT NOT NULL UNIQUE,
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted', 'revoked', 'expired')),
    invited_by UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    CONSTRAINT invitations_client_scope_ck CHECK ((role = 'client_reviewer') = (client_id IS NOT NULL))
);
-- v2.1 fix: spec's UNIQUE(workspace_id,email,status) blocks a 2nd revoked/expired invite for the same email.
-- The real invariant is one *pending* invite per (workspace,email).
CREATE UNIQUE INDEX invitations_one_pending ON public.workspace_invitations (workspace_id, email) WHERE status = 'pending';
