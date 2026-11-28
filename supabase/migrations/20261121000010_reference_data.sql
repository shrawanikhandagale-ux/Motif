-- =====================================================================
-- MOTIF v2.1 :: 10 Plan catalog (reference data lives in a migration, NOT seed.sql:
-- every signup needs plan 'free' to exist before the first auth.users insert)
-- entitlement_value: numeric cap | 1/0 flag | -1 = unlimited
-- =====================================================================
INSERT INTO public.plans (id, name, tier, target_type, price_cents, billing_interval) VALUES
  ('free',           'Free Individual', 'free',   'user',      0,    'month'),
  ('creator_pro',    'Creator Pro',     'pro',    'user',      900,  'month'),
  ('studio_starter', 'Studio Starter',  'studio', 'workspace', 2900, 'month'),
  ('studio_scale',   'Studio Scale',    'studio', 'workspace', 7900, 'month')
ON CONFLICT (id) DO NOTHING;
-- Set stripe_price_id per environment:  UPDATE public.plans SET stripe_price_id = 'price_...' WHERE id = '...';

INSERT INTO public.feature_entitlements (plan_id, feature_key, entitlement_value) VALUES
  ('free','storage_bytes',104857600),('free','max_active_projects',3),('free','max_seats',1),
  ('free','client_portals',0),('free','auto_publishing',0),('free','custom_branding',0),('free','seller_badge',0),('free','priority_processing',0),
  ('creator_pro','storage_bytes',10737418240),('creator_pro','max_active_projects',-1),('creator_pro','max_seats',1),
  ('creator_pro','client_portals',0),('creator_pro','auto_publishing',0),('creator_pro','custom_branding',0),('creator_pro','seller_badge',1),('creator_pro','priority_processing',1),
  ('studio_starter','storage_bytes',26843545600),('studio_starter','max_active_projects',-1),('studio_starter','max_seats',5),
  ('studio_starter','client_portals',1),('studio_starter','auto_publishing',0),('studio_starter','custom_branding',0),('studio_starter','seller_badge',0),('studio_starter','priority_processing',0),
  ('studio_scale','storage_bytes',107374182400),('studio_scale','max_active_projects',-1),('studio_scale','max_seats',-1),
  ('studio_scale','client_portals',1),('studio_scale','auto_publishing',1),('studio_scale','custom_branding',1),('studio_scale','seller_badge',0),('studio_scale','priority_processing',1)
ON CONFLICT (plan_id, feature_key) DO NOTHING;
