-- =====================================================================
-- MOTIF v2.1 :: 23 Learn Catalogue & Real Resource References (Batch 15)
-- Additive schema enhancements + idempotent curated catalogue seed.
-- =====================================================================

-- 23.1 Additive metadata columns for difficulty, outcomes, prerequisites & provider attribution
ALTER TABLE public.paths
  ADD COLUMN IF NOT EXISTS difficulty TEXT NOT NULL DEFAULT 'Foundation'
    CHECK (difficulty IN ('Foundation', 'Intermediate', 'Offscript')),
  ADD COLUMN IF NOT EXISTS learning_outcomes TEXT[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS prerequisites TEXT[] NOT NULL DEFAULT '{}';

ALTER TABLE public.resources
  ADD COLUMN IF NOT EXISTS provider_name TEXT NOT NULL DEFAULT 'MOTIF',
  ADD COLUMN IF NOT EXISTS difficulty TEXT NOT NULL DEFAULT 'Foundation'
    CHECK (difficulty IN ('Foundation', 'Intermediate', 'Offscript'));

-- 23.2 Curated 20-skill constellation (5 spokes x 4 nodes)
INSERT INTO public.skills (id, label, domain, spoke_index, node_index, description)
SELECT format('skill-%s-%s', lower(replace(d.domain, '/', '')), n.i),
       d.labels[n.i + 1], d.domain, d.spoke, n.i,
       'Unlocked by completing the associated Academy lesson or proving it in a Studio deliverable.'
FROM (VALUES
  ('Branding',  0, ARRAY['Positioning','Naming','Verbal Identity','Visual Identity']),
  ('Design',    1, ARRAY['Typography','Layout & Grid','Colour Theory','Composition']),
  ('UI/UX',     2, ARRAY['User Research','Wireframing','Interaction Design','Design Systems']),
  ('Marketing', 3, ARRAY['Content Planning','Social Distribution','Campaign Design','Analytics']),
  ('Strategy',  4, ARRAY['Creative Briefing','Audience Insight','Pricing','Client Management'])
) AS d(domain, spoke, labels)
CROSS JOIN generate_series(0, 3) AS n(i)
ON CONFLICT (id) DO UPDATE SET
  label = EXCLUDED.label,
  domain = EXCLUDED.domain,
  description = EXCLUDED.description;

-- 23.3 Structured Learning Paths (5 tracks with outcomes, difficulty & prerequisites)
INSERT INTO public.paths (id, title, slug, domain, tagline, description, estimated_hours, accent_color, difficulty, learning_outcomes, prerequisites) VALUES
  ('path-branding', 'Brand Foundations & Portfolio', 'brand-foundations', 'Branding',
   'Build identities and portfolios that hold.',
   'Positioning, naming, verbal identity, tactile typography, and portfolio case-study storytelling.',
   14, '#D9E638', 'Foundation',
   ARRAY['Define sharp brand positioning', 'Build a two-font typographic hierarchy', 'Publish a cohesive portfolio case study'],
   ARRAY['None — entry foundation track']),
  ('path-design', 'Graphic Design & Web Craft', 'graphic-design', 'Design',
   'Type, grid, colour, and modern web layout.',
   'Visual communication fundamentals, CSS Grid/Flexbox implementation, and accessible contrast systems.',
   16, '#FF5B3A', 'Foundation',
   ARRAY['Construct modular print and web grids', 'Pair display and monospace typefaces', 'Implement responsive CSS Grid systems'],
   ARRAY['Basic familiarity with visual editors or HTML/CSS']),
  ('path-uiux', 'UI/UX & Full-Stack Product Systems', 'ui-ux-essentials', 'UI/UX',
   'Design and engineer products people finish.',
   'User research, wireframing, Figma design systems, frontend/backend architecture, and WCAG accessibility.',
   18, '#7C5CFF', 'Intermediate',
   ARRAY['Run structured user interviews', 'Architect reusable component tokens', 'Connect accessible UIs to REST/Postgres backends'],
   ARRAY['Graphic Design & Web Craft or equivalent UI experience']),
  ('path-marketing', 'Digital Marketing & Data Analytics', 'creative-marketing', 'Marketing',
   'Get the work seen and measure what converts.',
   'Content calendars, distribution channels, campaign telemetry, and data-driven analytics.',
   12, '#2EC4B6', 'Foundation',
   ARRAY['Plan a multi-channel release calendar', 'Instrument conversion and retention metrics', 'Iterate campaigns from analytics cohorts'],
   ARRAY['None — entry foundation track']),
  ('path-strategy', 'Studio Business, Security & AI Readiness', 'creative-strategy', 'Strategy',
   'Think, price, secure, and scale independently.',
   'Freelancing, retainer pricing, client contracts, OWASP security hygiene, and practical AI/ML workflows.',
   15, '#F4A259', 'Offscript',
   ARRAY['Scope and price fixed-fee and retainer engagements', 'Apply OWASP Top 10 security practices', 'Evaluate practical AI and data workflows safely'],
   ARRAY['At least one completed studio brief or client project'])
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title,
  tagline = EXCLUDED.tagline,
  description = EXCLUDED.description,
  estimated_hours = EXCLUDED.estimated_hours,
  difficulty = EXCLUDED.difficulty,
  learning_outcomes = EXCLUDED.learning_outcomes,
  prerequisites = EXCLUDED.prerequisites;

-- 23.4 Structured Lessons (15 lessons, 3 per path)
INSERT INTO public.lessons (id, path_id, stage_number, lesson_order, title, summary, content_markdown, duration_minutes, associated_skill_id) VALUES
  ('les-brand-1', 'path-branding',  1, 1, 'What a brand actually is',          'Positioning and differentiation before pixels.',          '# Positioning Before Pixels', 30, 'skill-branding-0'),
  ('les-brand-2', 'path-branding',  1, 2, 'Naming & verbal manifesto',         'Criteria, trademark checks, and anti-jargon voice.',    '# Naming & Voice',            40, 'skill-branding-1'),
  ('les-brand-3', 'path-branding',  2, 1, 'Visual identity & portfolio craft', 'Logo systems, specimens, and case-study framing.',      '# Identity & Portfolio',      45, 'skill-branding-3'),
  ('les-design-1','path-design',    1, 1, 'Typography & optical hierarchy',    'Pairing grotesque display type with technical mono.',   '# Type Hierarchy',            45, 'skill-design-0'),
  ('les-design-2','path-design',    1, 2, 'Modular layout & CSS Grid',         'Swiss grid discipline translated to responsive CSS.',   '# Modular Grid Systems',      40, 'skill-design-1'),
  ('les-design-3','path-design',    2, 1, 'High-contrast colour systems',      'Ink, ivory, oxblood, and WCAG contrast verification.',  '# Contrast & Colour',         35, 'skill-design-2'),
  ('les-uiux-1',  'path-uiux',      1, 1, 'User research & problem framing',   'Structured interviews that uncover real friction.',     '# User Research',             40, 'skill-uiux-0'),
  ('les-uiux-2',  'path-uiux',      1, 2, 'Wireframing & interaction states',  'Task flows, loading/empty/error states, and prototypes.','# Wireframing & Flows',       45, 'skill-uiux-1'),
  ('les-uiux-3',  'path-uiux',      2, 1, 'Design systems & web APIs',         'Tokenized Figma components wired to real backends.',    '# Design Systems & APIs',     50, 'skill-uiux-3'),
  ('les-mkt-1',   'path-marketing', 1, 1, 'Content planning & editorial cadence','Sustainable release calendars across channels.',       '# Content Cadence',           35, 'skill-marketing-0'),
  ('les-mkt-2',   'path-marketing', 1, 2, 'Campaign launches & distribution',  'Multi-channel storytelling without paid-ad dependency.','# Campaign Launches',         40, 'skill-marketing-2'),
  ('les-mkt-3',   'path-marketing', 2, 1, 'Analytics & closed-loop telemetry', 'Measuring retention, cohorts, and conversion funnels.', '# Marketing Analytics',       45, 'skill-marketing-3'),
  ('les-str-1',   'path-strategy',  1, 1, 'Freelancing, pricing & retainers',  'Value-based scoping, milestones, and payment terms.',   '# Pricing & Retainers',       45, 'skill-strategy-2'),
  ('les-str-2',   'path-strategy',  1, 2, 'OWASP security for web studios',    'Auth, RLS, input validation, and secret hygiene.',      '# Web Security Hygiene',      50, 'skill-strategy-3'),
  ('les-str-3',   'path-strategy',  2, 1, 'Practical AI & data workflows',     'Evaluating ML/AI models and data pipelines responsibly.','# AI & Data Workflows',       45, 'skill-strategy-1')
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title,
  summary = EXCLUDED.summary,
  duration_minutes = EXCLUDED.duration_minutes,
  associated_skill_id = EXCLUDED.associated_skill_id;

-- 23.5 Practical Studio Briefs (5 briefs + 15 deliverables)
INSERT INTO public.briefs (id, path_id, title, client_name, domain, deliverables_spec, constraints, skills_unlocked, estimated_hours) VALUES
  ('brief-cafe',      'path-branding',  'Identity & Packaging for an Independent Coffee Roaster', 'Ember & Oak',        'Branding',
   'Logo suite, two-font specimen, packaging dieline, and one-page brand guidelines.',
   ARRAY['Max 2 typefaces', 'Print + digital contrast verified'], ARRAY['skill-branding-0','skill-branding-3'], 10),
  ('brief-web-grid',  'path-design',    'Responsive Editorial Specimen Page',                     'Offscript Press',    'Design',
   'Responsive CSS Grid editorial layout with accessible colour tokens and typographic scale.',
   ARRAY['Zero horizontal overflow at 375px', 'WCAG AA contrast'], ARRAY['skill-design-0','skill-design-1'], 8),
  ('brief-app',       'path-uiux',      'Authenticated Onboarding & Dashboard Flow',              'Streakly',           'UI/UX',
   'Wireframes, interactive Figma component kit, and accessible form validation states.',
   ARRAY['Mobile first', 'Keyboard accessible'], ARRAY['skill-uiux-0','skill-uiux-1','skill-uiux-3'], 12),
  ('brief-launch',    'path-marketing', '30-Day Zine Drop Campaign & Analytics Plan',             'Drift Collective',   'Marketing',
   'Editorial calendar, launch sequence copy, and KPI funnel tracking sheet.',
   ARRAY['4+ channels', 'Measurable conversion events'], ARRAY['skill-marketing-0','skill-marketing-2','skill-marketing-3'], 8),
  ('brief-retainer',  'path-strategy',  'Studio Retainer Proposal & Security Checklist',          'Kilo Apparel',       'Strategy',
   'Plain-English client retainer scope, milestone schedule, and OWASP launch checklist.',
   ARRAY['Clear IP terms', 'OWASP Top 10 verified'], ARRAY['skill-strategy-2','skill-strategy-3'], 6)
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title,
  deliverables_spec = EXCLUDED.deliverables_spec,
  skills_unlocked = EXCLUDED.skills_unlocked;

INSERT INTO public.brief_deliverables (id, brief_id, title, required_format, sort_order) VALUES
  ('bd-cafe-1', 'brief-cafe',     'Primary logo & monochrome lockups',  'SVG / PDF',   1),
  ('bd-cafe-2', 'brief-cafe',     'Colour & typography specimen',       'PDF',         2),
  ('bd-cafe-3', 'brief-cafe',     'Packaging bag dieline',              'PDF / AI',    3),
  ('bd-grid-1', 'brief-web-grid', '12-column responsive grid spec',     'CSS / Figma', 1),
  ('bd-grid-2', 'brief-web-grid', 'Accessible colour token sheet',      'JSON / CSS',  2),
  ('bd-grid-3', 'brief-web-grid', 'Live HTML/CSS specimen build',       'URL / Repo',  3),
  ('bd-app-1',  'brief-app',      'User interview synthesis',           'Markdown',    1),
  ('bd-app-2',  'brief-app',      'Onboarding & auth wireframes',       'Figma / PDF', 2),
  ('bd-app-3',  'brief-app',      'Component token library',            'Figma',       3),
  ('bd-mkt-1',  'brief-launch',   '4-week content drop calendar',       'CSV / MD',    1),
  ('bd-mkt-2',  'brief-launch',   'Newsletter & social copy pack',      'Markdown',    2),
  ('bd-mkt-3',  'brief-launch',   'Conversion & retention scorecard',   'Sheet / PDF', 3),
  ('bd-str-1',  'brief-retainer', 'Retainer SOW & milestone schedule',  'PDF',         1),
  ('bd-str-2',  'brief-retainer', 'Pricing & margin worksheet',         'Sheet / PDF', 2),
  ('bd-str-3',  'brief-retainer', 'OWASP pre-launch security checklist','Markdown',    3)
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title,
  required_format = EXCLUDED.required_format;

-- 23.6 Curated, Verifiable Real Provider Resources (18 canonical references)
INSERT INTO public.resources (id, title, category, domain, format_label, description, external_url, provider_name, difficulty, is_featured) VALUES
  ('res-mdn-learn',        'MDN Web Docs: Learn Web Development',        'guide',    'UI/UX',     'Web Docs',     'Canonical curriculum covering HTML, CSS Grid, JavaScript, accessibility, and web APIs.', 'https://developer.mozilla.org/en-US/docs/Learn', 'MDN Web Docs', 'Foundation', true),
  ('res-mdn-css-grid',     'MDN CSS Grid Layout Guide',                  'guide',    'Design',    'Reference',    'Complete technical reference for responsive two-dimensional CSS grid architectures.', 'https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_grid_layout', 'MDN Web Docs', 'Foundation', false),
  ('res-freecodecamp',     'freeCodeCamp Full-Stack & Python Curriculum', 'guide',   'UI/UX',     'Interactive',  'Free interactive certifications for responsive web design, JS algorithms, APIs, and backend.', 'https://www.freecodecamp.org/learn/', 'freeCodeCamp', 'Foundation', true),
  ('res-w3schools',        'W3Schools HTML, CSS, SQL & JS Tutorials',    'guide',    'Design',    'Reference',    'Quick-reference syntax examples and try-it sandboxes for web and SQL fundamentals.', 'https://www.w3schools.com/', 'W3Schools', 'Foundation', false),
  ('res-github-docs',      'GitHub Docs: Git & Collaborative Workflows', 'guide',    'Strategy',  'Docs',         'Official documentation for branching, pull requests, code review, and CI/CD actions.', 'https://docs.github.com/en/get-started', 'GitHub Docs', 'Foundation', false),
  ('res-figma-learn',      'Figma Design Systems & Auto-Layout',         'tool',     'UI/UX',     'Video & Docs', 'Official Figma guides on components, variants, variables, and responsive prototyping.', 'https://help.figma.com/hc/en-us/categories/360002042553-Figma-Design', 'Figma', 'Foundation', true),
  ('res-wcag',             'W3C WCAG 2.2 Accessibility Guidelines',      'reading',  'UI/UX',     'Specification','International standard for perceivable, operable, and high-contrast digital interfaces.', 'https://www.w3.org/WAI/standards-guidelines/wcag/', 'W3C WAI', 'Intermediate', false),
  ('res-google-fonts',     'Google Fonts Open-Source Type Library',      'specimen', 'Branding',  'OTF / WOFF2',  'Open-source typefaces including Bricolage Grotesque and DM Mono with specimen previews.', 'https://fonts.google.com/', 'Google Fonts', 'Foundation', true),
  ('res-thinking-type',    'Thinking with Type by Ellen Lupton',         'reading',  'Design',    'Web Book',     'Foundational guide to letterforms, hierarchy, grids, and editorial typography.', 'https://thinkingwithtype.com/', 'Ellen Lupton', 'Foundation', false),
  ('res-material-3',       'Material Design 3 Tokens & Motion',          'template', 'UI/UX',     'Design Spec',  'Reference architecture for design tokens, elevation, colour roles, and accessible states.', 'https://m3.material.io/', 'Google Design', 'Intermediate', false),
  ('res-hubspot-academy',  'HubSpot Academy: Inbound & Content Strategy','guide',    'Marketing', 'Certification','Free structured courses on content marketing, email retention, and CRM funnels.', 'https://academy.hubspot.com/', 'HubSpot Academy', 'Foundation', true),
  ('res-google-skillshop', 'Google Skillshop: GA4 & Search Analytics',   'guide',    'Marketing', 'Certification','Official Google Analytics 4 measurement, attribution, and search console training.', 'https://skillshop.withgoogle.com/', 'Google Skillshop', 'Intermediate', false),
  ('res-kaggle-learn',     'Kaggle Learn: Python, Pandas & Intro to ML', 'guide',    'Strategy',  'Notebooks',    'Hands-on micro-courses in Python, SQL, data visualization, and machine learning.', 'https://www.kaggle.com/learn', 'Kaggle Learn', 'Intermediate', true),
  ('res-google-ml',        'Google Machine Learning Crash Course',       'guide',    'Strategy',  'Course',       'Practical machine learning fundamentals, evaluation metrics, and neural networks.', 'https://developers.google.com/machine-learning/crash-course', 'Google Developers', 'Intermediate', false),
  ('res-ms-learn-ai',      'Microsoft Learn: AI & Data Engineering',     'guide',    'Strategy',  'Modules',      'Structured learning paths for generative AI, data analytics, and cloud architecture.', 'https://learn.microsoft.com/en-us/training/browse/?products=ai-services', 'Microsoft Learn', 'Intermediate', false),
  ('res-owasp-top10',      'OWASP Top 10 Web Application Security Risks','reading',  'Strategy',  'Security Spec','Industry-standard awareness guide for injection, broken access control, and auth flaws.', 'https://owasp.org/www-project-top-ten/', 'OWASP', 'Offscript', true),
  ('res-owasp-cheatsheet', 'OWASP Cheat Sheet Series',                   'guide',    'Strategy',  'Playbook',     'Actionable engineering checklists for session management, CSRF, XSS, and secrets.', 'https://cheatsheetseries.owasp.org/', 'OWASP', 'Offscript', false),
  ('res-openlearn-biz',    'OpenLearn: Freelancing & Creative Business', 'reading',  'Branding',  'CC BY-NC-SA',  'Open University courses on independent business models, IP, and client management.', 'https://www.open.edu/openlearn/money-business/free-courses', 'OpenLearn', 'Foundation', false)
ON CONFLICT (id) DO UPDATE SET
  title = EXCLUDED.title,
  category = EXCLUDED.category,
  domain = EXCLUDED.domain,
  format_label = EXCLUDED.format_label,
  description = EXCLUDED.description,
  external_url = EXCLUDED.external_url,
  provider_name = EXCLUDED.provider_name,
  difficulty = EXCLUDED.difficulty,
  is_featured = EXCLUDED.is_featured;
