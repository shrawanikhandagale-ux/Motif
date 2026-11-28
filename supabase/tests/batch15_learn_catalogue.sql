-- =====================================================================
-- MOTIF Batch 15: Learn Catalogue & Resource Integrations SQL Tests
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.act_as(uid uuid, em text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'email', em, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.act_as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('role', 'postgres', true);
  PERFORM set_config('request.jwt.claims', '', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.assert(cond boolean, msg text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT coalesce(cond, false) THEN
    RAISE EXCEPTION 'ASSERTION FAILED: %', msg;
  END IF;
END $$;

DO $$
DECLARE
  v_skills_cnt int;
  v_paths_cnt int;
  v_lessons_cnt int;
  v_briefs_cnt int;
  v_deliv_cnt int;
  v_res_cnt int;
  v_bad_urls int;
  v_missing_meta int;
  u1 uuid := gen_random_uuid();
  u2 uuid := gen_random_uuid();
  v_cnt int;
  v_sample_path record;
  v_sample_lesson record;
  v_sample_res_id text;
BEGIN
  PERFORM pg_temp.act_as_service();

  SELECT count(*) INTO v_skills_cnt FROM public.skills;
  SELECT count(*) INTO v_paths_cnt FROM public.paths;
  SELECT count(*) INTO v_lessons_cnt FROM public.lessons;
  SELECT count(*) INTO v_briefs_cnt FROM public.briefs;
  SELECT count(*) INTO v_deliv_cnt FROM public.brief_deliverables;
  SELECT count(*) INTO v_res_cnt FROM public.resources;

  PERFORM pg_temp.assert(v_skills_cnt >= 20, format('Expected >= 20 skills, got %s', v_skills_cnt));
  PERFORM pg_temp.assert(v_paths_cnt >= 5, format('Expected >= 5 paths, got %s', v_paths_cnt));
  PERFORM pg_temp.assert(v_lessons_cnt >= 15, format('Expected >= 15 lessons, got %s', v_lessons_cnt));
  PERFORM pg_temp.assert(v_briefs_cnt >= 5, format('Expected >= 5 briefs, got %s', v_briefs_cnt));
  PERFORM pg_temp.assert(v_deliv_cnt >= 15, format('Expected >= 15 brief deliverables, got %s', v_deliv_cnt));
  PERFORM pg_temp.assert(v_res_cnt >= 18, format('Expected >= 18 resources, got %s', v_res_cnt));

  SELECT count(*) INTO v_bad_urls
  FROM public.resources
  WHERE id NOT IN ('res-brief-template', 'res-type-specimen')
    AND (external_url IS NULL OR external_url NOT LIKE 'https://%');
  PERFORM pg_temp.assert(v_bad_urls = 0, format('Found %s curated resources without https:// external_url', v_bad_urls));

  SELECT count(*) INTO v_missing_meta
  FROM public.paths
  WHERE id LIKE 'path-%'
    AND (difficulty IS NULL
     OR array_length(learning_outcomes, 1) IS NULL
     OR array_length(prerequisites, 1) IS NULL);
  PERFORM pg_temp.assert(v_missing_meta = 0, format('Found %s curated paths missing difficulty/outcomes/prerequisites', v_missing_meta));

  -- Idempotent upsert check on an existing path
  SELECT id, slug, title, domain, tagline, description, difficulty
  INTO v_sample_path
  FROM public.paths
  LIMIT 1;

  INSERT INTO public.paths (id, slug, title, domain, tagline, description, difficulty)
  VALUES (v_sample_path.id, v_sample_path.slug, v_sample_path.title, v_sample_path.domain, v_sample_path.tagline, v_sample_path.description, v_sample_path.difficulty)
  ON CONFLICT (id) DO UPDATE SET title = EXCLUDED.title;

  SELECT count(*) INTO v_cnt FROM public.paths;
  PERFORM pg_temp.assert(v_cnt = v_paths_cnt, 'Idempotent upsert changed path count');

  -- User isolation on user_progress & user_saved_resources
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u1, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b15_u1@test.dev', '{"full_name":"B15 U1"}', now(), now()),
    (u2, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b15_u2@test.dev', '{"full_name":"B15 U2"}', now(), now());

  SELECT id, path_id INTO v_sample_lesson FROM public.lessons LIMIT 1;
  SELECT id INTO v_sample_res_id FROM public.resources WHERE external_url LIKE 'https://%' LIMIT 1;

  PERFORM pg_temp.act_as(u1, 'b15_u1@test.dev');
  INSERT INTO public.user_progress (user_id, entity_id, entity_type)
  VALUES (u1, v_sample_lesson.id, 'lesson');
  INSERT INTO public.user_saved_resources (user_id, resource_id)
  VALUES (u1, v_sample_res_id);

  SELECT count(*) INTO v_cnt FROM public.user_progress WHERE user_id = u1;
  PERFORM pg_temp.assert(v_cnt = 1, 'u1 should read own user_progress');

  SELECT count(*) INTO v_cnt FROM public.user_saved_resources WHERE user_id = u1;
  PERFORM pg_temp.assert(v_cnt = 1, 'u1 should read own user_saved_resources');

  PERFORM pg_temp.act_as(u2, 'b15_u2@test.dev');
  SELECT count(*) INTO v_cnt FROM public.user_progress WHERE user_id = u1;
  PERFORM pg_temp.assert(v_cnt = 0, 'u2 must not read u1 user_progress');

  SELECT count(*) INTO v_cnt FROM public.user_saved_resources WHERE user_id = u1;
  PERFORM pg_temp.assert(v_cnt = 0, 'u2 must not read u1 user_saved_resources');
END $$;

ROLLBACK;
