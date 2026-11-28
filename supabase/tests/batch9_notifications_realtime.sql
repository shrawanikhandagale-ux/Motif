-- =====================================================================
-- MOTIF Batch 9 Notifications, Preferences & Realtime SQL Tests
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
BEGIN IF NOT coalesce(cond, false) THEN RAISE EXCEPTION 'ASSERTION FAILED: %', msg; END IF; END $$;

DO $$
DECLARE
  u_own  uuid := gen_random_uuid();
  u_mem  uuid := gen_random_uuid();
  u_rev  uuid := gen_random_uuid();
  u_oth  uuid := gen_random_uuid();
  v_ws   uuid;
  v_cli  uuid;
  v_proj uuid;
  v_del  uuid;
  v_sub  uuid;
  v_tok1 text;
  v_tok2 text;
  v_nid  uuid;
  v_page jsonb;
  v_cnt  bigint;
BEGIN
  PERFORM pg_temp.act_as_service();
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) VALUES
    (u_own, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b9own@test.dev', '{"full_name":"B9 Own"}', now(), now()),
    (u_mem, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b9mem@test.dev', '{"full_name":"B9 Mem"}', now(), now()),
    (u_rev, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b9rev@test.dev', '{"full_name":"B9 Rev"}', now(), now()),
    (u_oth, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'b9oth@test.dev', '{"full_name":"B9 Oth"}', now(), now());

  -- 1. Verify realtime publication & replica identity
  PERFORM pg_temp.assert(
    EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'notifications'),
    'notifications in supabase_realtime publication'
  );
  PERFORM pg_temp.assert(
    (SELECT relreplident FROM pg_class WHERE oid = 'public.notifications'::regclass) = 'f',
    'notifications has REPLICA IDENTITY FULL'
  );

  -- 2. Studio setup + invitations (invite_received, invite_accepted, invite_revoked)
  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  SELECT id INTO v_ws FROM public.create_studio_workspace('B9 Studio', 'b9-studio');
  PERFORM pg_temp.act_as_service();
  UPDATE public.workspaces SET plan_id = 'studio_starter', plan = 'studio' WHERE id = v_ws;

  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  v_tok1 := public.create_workspace_invitation(v_ws, 'b9mem@test.dev', 'member');
  v_tok2 := public.create_workspace_invitation(v_ws, 'b9oth@test.dev', 'member');
  PERFORM public.revoke_workspace_invitation(
    (SELECT id FROM public.workspace_invitations WHERE workspace_id = v_ws AND email = 'b9oth@test.dev' AND status = 'pending')
  );

  PERFORM pg_temp.act_as(u_mem, 'b9mem@test.dev');
  PERFORM pg_temp.assert(public.get_unread_notification_count() = 1, 'invitee got invite_received');
  PERFORM public.accept_workspace_invitation(v_tok1);

  PERFORM pg_temp.act_as(u_oth, 'b9oth@test.dev');
  PERFORM pg_temp.assert(
    EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_oth AND type = 'invite_revoked'),
    'revoked invitee received invite_revoked'
  );

  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  PERFORM pg_temp.assert(
    EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_own AND type = 'invite_accepted'),
    'inviter received invite_accepted'
  );

  -- 3. Project assign/unassign + failed rollback produces zero notifications
  v_proj := public.create_project_from_brief(v_ws, 'B9 Project');
  PERFORM public.assign_project_member(v_proj, u_mem);
  PERFORM public.unassign_project_member(v_proj, u_mem);

  PERFORM pg_temp.act_as(u_mem, 'b9mem@test.dev');
  PERFORM pg_temp.assert(
    EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_mem AND type = 'project_unassigned'),
    'member received project_unassigned'
  );

  -- Failed subtransaction must not persist notification
  BEGIN
    PERFORM public.assign_project_member(v_proj, u_oth);
    RAISE EXCEPTION 'force_rollback';
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
  PERFORM pg_temp.assert(
    NOT EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_oth AND entity_id = v_proj),
    'rolled back op emitted no notification'
  );

  -- 4. Deliverable submission + staff-note privacy
  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  INSERT INTO public.clients (workspace_id, name, industry, status, contact_email) VALUES (v_ws, 'B9 Cli', 'Design', 'active', 'c@b9.dev') RETURNING id INTO v_cli;
  INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
  VALUES (v_ws, v_cli, v_proj, 'B9 Deliv', 'B9 Cli', 'Doing') RETURNING id INTO v_del;
  INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
  VALUES (v_del, v_ws, 'TOP_SECRET_STAFF_NOTE', u_own);

  PERFORM pg_temp.act_as(u_mem, 'b9mem@test.dev');
  v_sub := public.submit_deliverable_for_review(v_del, '{}'::uuid[], 'Ready for check');

  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  PERFORM pg_temp.assert(
    EXISTS (
      SELECT 1 FROM public.notifications
       WHERE user_id = u_own AND type = 'deliverable_submitted'
         AND body NOT LIKE '%TOP_SECRET_STAFF_NOTE%'
    ),
    'owner received deliverable_submitted without staff note leak'
  );

  -- 5. Billing notification + idempotent dedupe + non-disableable essential alert
  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  PERFORM public.update_notification_preferences(false, false, false, false, false);

  PERFORM pg_temp.act_as_service();
  INSERT INTO public.subscriptions (owner_type, owner_id, plan_id, provider_customer_id, provider_subscription_id, status, current_period_start, current_period_end)
  VALUES ('workspace', v_ws, 'studio_starter', 'cus_b9', 'sub_b9', 'active', now(), now() + interval '30 days');

  -- Emit duplicate with same dedupe_key -> must stay 1 row
  PERFORM private.emit_notification(u_own, v_ws, 'billing_updated', 'Dup', 'Dup', '/billing', 'subscription', NULL, 'dedupe-b9-1');
  PERFORM private.emit_notification(u_own, v_ws, 'billing_updated', 'Dup', 'Dup', '/billing', 'subscription', NULL, 'dedupe-b9-1');

  -- Non-member cannot receive workspace-scoped notification
  PERFORM private.emit_notification(u_oth, v_ws, 'project_assigned', 'Leak', 'Leak', '/leak', 'project', v_proj, 'leak-b9-1');

  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  PERFORM pg_temp.assert(
    EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_own AND type = 'billing_updated'),
    'essential billing_updated delivered even when optional prefs disabled'
  );
  PERFORM pg_temp.assert(
    (SELECT count(*) FROM public.notifications WHERE user_id = u_own AND dedupe_key = 'dedupe-b9-1') = 1,
    'dedupe_key prevented duplicate notification'
  );
  PERFORM pg_temp.act_as(u_oth, 'b9oth@test.dev');
  PERFORM pg_temp.assert(
    NOT EXISTS (SELECT 1 FROM public.notifications WHERE user_id = u_oth AND dedupe_key = 'leak-b9-1'),
    'non-member rejected by emit_notification'
  );

  -- 6. Cross-user isolation, read/unread, pagination, bulk read, dismiss
  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  v_page := public.list_notifications(2, 0, false);
  PERFORM pg_temp.assert(jsonb_array_length(v_page -> 'items') = 2 AND (v_page ->> 'has_more')::boolean = true, 'pagination page 1 works');
  v_nid := ((v_page -> 'items') -> 0 ->> 'id')::uuid;

  -- Cross-user mark_read / dismiss returns false and modifies nothing
  PERFORM pg_temp.act_as(u_oth, 'b9oth@test.dev');
  PERFORM pg_temp.assert(public.mark_notification_read(v_nid) = false, 'cross-user mark_notification_read denied');
  PERFORM pg_temp.assert(public.dismiss_notification(v_nid) = false, 'cross-user dismiss_notification denied');

  PERFORM pg_temp.act_as(u_own, 'b9own@test.dev');
  PERFORM pg_temp.assert(public.mark_notification_read(v_nid) = true, 'owner marks single notification read');
  PERFORM pg_temp.assert(public.mark_all_notifications_read(NULL) >= 1, 'owner marks all read');
  PERFORM pg_temp.assert(public.get_unread_notification_count() = 0, 'unread count is 0 after mark_all_read');
  PERFORM pg_temp.assert(public.dismiss_notification(v_nid) = true, 'owner dismisses notification');
END $$;

ROLLBACK;
SELECT 'Batch 9 notifications and realtime SQL tests passed' AS result;
