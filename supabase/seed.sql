-- =====================================================================
-- MOTIF :: demo curriculum seed (safe to re-run). Plans/entitlements are in migration 10.
-- =====================================================================
INSERT INTO public.paths (id, title, slug, domain, tagline, description, estimated_hours, accent_color) VALUES
  ('path-branding',  'Brand Foundations',    'brand-foundations',  'Branding',  'Build identities that hold.',      'Positioning, naming, voice and identity systems.', 14, '#D9E638'),
  ('path-design',    'Graphic Design Craft', 'graphic-design',     'Design',    'Type, grid, colour, composition.', 'The visual fundamentals behind every layout.',     16, '#FF5B3A'),
  ('path-uiux',      'UI/UX Essentials',     'ui-ux-essentials',   'UI/UX',     'Design products people finish.',   'Research, flows, wireframes, interface systems.',  18, '#7C5CFF'),
  ('path-marketing', 'Creative Marketing',   'creative-marketing', 'Marketing', 'Get the work seen.',               'Channels, campaigns and content calendars.',       12, '#2EC4B6'),
  ('path-strategy',  'Creative Strategy',    'creative-strategy',  'Strategy',  'Think before you make.',           'Briefs, audiences, pricing and client work.',      10, '#F4A259')
ON CONFLICT (id) DO NOTHING;

-- 5 spokes x 4 nodes = the 20-skill constellation
INSERT INTO public.skills (id, label, domain, spoke_index, node_index, description)
SELECT format('skill-%s-%s', lower(replace(d.domain, '/', '')), n.i),
       d.labels[n.i + 1], d.domain, d.spoke, n.i, 'Unlocked by completing the related lesson or proving it on a studio project.'
FROM (VALUES
  ('Branding',  0, ARRAY['Positioning','Naming','Verbal Identity','Visual Identity']),
  ('Design',    1, ARRAY['Typography','Layout & Grid','Colour Theory','Composition']),
  ('UI/UX',     2, ARRAY['User Research','Wireframing','Interaction Design','Design Systems']),
  ('Marketing', 3, ARRAY['Content Planning','Social Distribution','Campaign Design','Analytics']),
  ('Strategy',  4, ARRAY['Creative Briefing','Audience Insight','Pricing','Client Management'])
) AS d(domain, spoke, labels)
CROSS JOIN generate_series(0, 3) AS n(i)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.lessons (id, path_id, stage_number, lesson_order, title, summary, content_markdown, duration_minutes, associated_skill_id) VALUES
  ('les-brand-1', 'path-branding', 1, 1, 'What a brand actually is',  'Positioning before pixels.',    '# What a brand actually is', 30, 'skill-branding-0'),
  ('les-brand-2', 'path-branding', 1, 2, 'Naming that sticks',        'Criteria, process, checks.',    '# Naming that sticks',       40, 'skill-branding-1'),
  ('les-design-1','path-design',   1, 1, 'Type that works',           'Pairing, hierarchy, rhythm.',   '# Type that works',          45, 'skill-design-0'),
  ('les-uiux-1',  'path-uiux',     1, 1, 'Talking to users',          'Interviews that yield insight.','# Talking to users',         40, 'skill-uiux-0'),
  ('les-mkt-1',   'path-marketing',1, 1, 'Plan a content calendar',   'Cadence beats bursts.',         '# Plan a content calendar',  35, 'skill-marketing-0')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.briefs (id, path_id, title, client_name, domain, deliverables_spec, constraints, skills_unlocked, estimated_hours) VALUES
  ('brief-cafe', 'path-branding', 'Identity for a neighbourhood coffee roaster', 'Ember & Oak', 'Branding',
   'Logo suite, colour palette, one-page guidelines.', ARRAY['Max 2 typefaces','Print + digital use'], ARRAY['skill-branding-0','skill-branding-3'], 10),
  ('brief-app',  'path-uiux',     'Onboarding flow for a habit tracker',        'Streakly',    'UI/UX',
   'Three-screen onboarding, clickable prototype.',  ARRAY['Mobile first','WCAG AA'],            ARRAY['skill-uiux-0','skill-uiux-1'], 8)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.brief_deliverables (id, brief_id, title, required_format, sort_order) VALUES
  ('bd-cafe-1','brief-cafe','Primary logo + variations','SVG / PDF',1),
  ('bd-cafe-2','brief-cafe','Colour palette','ASE / PDF',2),
  ('bd-cafe-3','brief-cafe','Brand guidelines (1 page)','PDF',3),
  ('bd-app-1','brief-app','Onboarding wireframes','Figma / PDF',1),
  ('bd-app-2','brief-app','Clickable prototype','Link',2)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.resources (id, title, category, domain, format_label, description, external_url, is_featured) VALUES
  ('res-brief-template','Creative brief template','template','Strategy','PDF','A one-page brief you can reuse with every client.', NULL, true),
  ('res-type-specimen','Type pairing specimen sheet','specimen','Design','PDF','Quick-reference pairings with hierarchy examples.', NULL, false),
  ('res-wireframe-kit','Wireframe starter kit','tool','UI/UX','Figma','Low-fi components for fast flows.', 'https://www.figma.com/community', false)
ON CONFLICT (id) DO NOTHING;
