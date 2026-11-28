-- =====================================================================
-- MOTIF v2.1 :: 03 Department 01 LEARN (global catalog + personal progress)
-- =====================================================================
CREATE TABLE public.paths (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    slug TEXT NOT NULL UNIQUE,
    domain TEXT NOT NULL CHECK (domain IN ('Branding', 'Design', 'UI/UX', 'Marketing', 'Strategy')),
    tagline TEXT NOT NULL,
    description TEXT NOT NULL,
    estimated_hours INT NOT NULL DEFAULT 10,
    accent_color TEXT NOT NULL DEFAULT '#D9E638',
    is_published BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.skills (
    id TEXT PRIMARY KEY,
    label TEXT NOT NULL,
    domain TEXT NOT NULL CHECK (domain IN ('Branding', 'Design', 'UI/UX', 'Marketing', 'Strategy')),
    spoke_index INT NOT NULL CHECK (spoke_index BETWEEN 0 AND 4),
    node_index INT NOT NULL CHECK (node_index BETWEEN 0 AND 3),
    description TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (spoke_index, node_index)
);

CREATE TABLE public.lessons (
    id TEXT PRIMARY KEY,
    path_id TEXT NOT NULL REFERENCES public.paths(id) ON DELETE CASCADE,
    stage_number INT NOT NULL,
    lesson_order INT NOT NULL,
    title TEXT NOT NULL,
    summary TEXT NOT NULL,
    content_markdown TEXT,
    duration_minutes INT NOT NULL DEFAULT 30,
    associated_skill_id TEXT REFERENCES public.skills(id) ON DELETE SET NULL,
    is_published BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (path_id, stage_number, lesson_order)
);

CREATE TABLE public.briefs (
    id TEXT PRIMARY KEY,
    path_id TEXT REFERENCES public.paths(id) ON DELETE SET NULL,
    title TEXT NOT NULL,
    client_name TEXT NOT NULL,
    domain TEXT NOT NULL CHECK (domain IN ('Branding', 'Design', 'UI/UX', 'Marketing', 'Strategy')),
    deliverables_spec TEXT NOT NULL,
    constraints TEXT[] NOT NULL DEFAULT '{}',
    skills_unlocked TEXT[] NOT NULL DEFAULT '{}',   -- skill ids
    estimated_hours INT NOT NULL DEFAULT 8,
    is_official BOOLEAN NOT NULL DEFAULT true,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE public.brief_deliverables (
    id TEXT PRIMARY KEY,
    brief_id TEXT NOT NULL REFERENCES public.briefs(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    required_format TEXT NOT NULL,
    sort_order INT NOT NULL DEFAULT 0
);

CREATE TABLE public.resources (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    category TEXT NOT NULL CHECK (category IN ('tool', 'specimen', 'template', 'guide', 'reading')),
    domain TEXT NOT NULL CHECK (domain IN ('Branding', 'Design', 'UI/UX', 'Marketing', 'Strategy')),
    format_label TEXT NOT NULL,
    description TEXT NOT NULL,
    external_url TEXT,
    storage_asset_path TEXT,
    is_featured BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now())
);

-- Personal progress (belongs to the user, survives studio join/leave) --------
CREATE TABLE public.user_progress (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    entity_id TEXT NOT NULL,
    entity_type TEXT NOT NULL CHECK (entity_type IN ('lesson', 'brief', 'path', 'checklist_item')),
    completed_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    UNIQUE (user_id, entity_id, entity_type)
);

CREATE TABLE public.user_skills (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    skill_id TEXT NOT NULL REFERENCES public.skills(id) ON DELETE CASCADE,
    unlocked_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    proven_in_studio BOOLEAN NOT NULL DEFAULT false,
    UNIQUE (user_id, skill_id)
);

CREATE TABLE public.user_saved_resources (
    user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    resource_id TEXT NOT NULL REFERENCES public.resources(id) ON DELETE CASCADE,
    saved_at TIMESTAMPTZ NOT NULL DEFAULT timezone('utc', now()),
    PRIMARY KEY (user_id, resource_id)
);
