// End-to-end 5-module Supabase integration + multi-user isolation test (Stage C).
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { createTestSupabaseClient } = await vite.ssrLoadModule('/src/lib/supabase.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

const mkUser = async (email, name) => {
  const r = await fetch(`${API_URL}/auth/v1/admin/users`, {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!', email_confirm: true, user_metadata: { full_name: name } }),
  });
  return (await r.json()).id;
};

const tag = Date.now();
let u1;
let u2;
let passed = false;

try {
  u1 = await mkUser(`b12_u1_${tag}@test.dev`, 'B12 User 1');
  u2 = await mkUser(`b12_u2_${tag}@test.dev`, 'B12 User 2');

  const sb1 = createTestSupabaseClient(API_URL, ANON_KEY);
  const sb2 = createTestSupabaseClient(API_URL, ANON_KEY);
  await sb1.auth.signInWithPassword({ email: `b12_u1_${tag}@test.dev`, password: 'Password123!' });
  await sb2.auth.signInWithPassword({ email: `b12_u2_${tag}@test.dev`, password: 'Password123!' });

  // 1. Workspace membership + personal workspace
  const { data: wsRows } = await sb1.from('workspace_members').select('workspace_id, role').eq('user_id', u1);
  assert(wsRows?.length === 1 && wsRows[0].role === 'owner', 'u1 has personal workspace');
  const ws1 = wsRows[0].workspace_id;

  // 2. Learn: user_progress persisted and isolated
  const { error: lpErr } = await sb1.from('user_progress').insert({ user_id: u1, entity_id: 'les-1', entity_type: 'lesson' });
  assert(!lpErr, `learn user_progress failed: ${lpErr?.message}`);
  const { data: u2Prog } = await sb2.from('user_progress').select('*').eq('user_id', u1);
  assert((u2Prog?.length ?? 0) === 0, 'u2 cannot read u1 learn progress');

  // 3. Create: create_project_from_brief + soft_delete
  const { data: projId, error: pErr } = await sb1.rpc('create_project_from_brief', {
    p_workspace_id: ws1,
    p_title: 'B12 Studio Project',
    p_summary: 'Branding studio project',
  });
  assert(!pErr && projId, `create_project_from_brief failed: ${pErr?.message}`);
  const { data: u2Projs } = await sb2.from('projects').select('*').eq('id', projId);
  assert((u2Projs?.length ?? 0) === 0, 'u2 cannot see u1 project');

  // 4. Market: marketplace_listings + campaigns + content_posts
  const { data: listRow, error: lErr } = await sb1
    .from('marketplace_listings')
    .insert({
      workspace_id: ws1,
      seller_id: u1,
      title: 'B12 Zine',
      slug: `b12-zine-${tag}`,
      tagline: 'Tactile zine',
      description: 'Independent zine',
      category: 'zine',
      price_cents: 2400,
      is_published: true,
    })
    .select('id')
    .single();
  assert(!lErr && listRow?.id, `marketplace_listings insert failed: ${lErr?.message}`);

  const { data: cmpRow, error: cmpErr } = await sb1
    .from('campaigns')
    .insert({ workspace_id: ws1, title: 'B12 Drop', channel: 'instagram', status: 'planned' })
    .select('id')
    .single();
  assert(!cmpErr && cmpRow?.id, `campaigns insert failed: ${cmpErr?.message}`);

  const { error: postErr } = await sb1.from('content_posts').insert({
    workspace_id: ws1,
    campaign_id: cmpRow.id,
    title: 'Launch Teaser',
    channel: 'Instagram',
    scheduled_date: '2026-12-01',
    status: 'idea',
  });
  assert(!postErr, `content_posts insert failed: ${postErr?.message}`);

  // 5. Manage: clients + deliverables + submit_deliverable_for_review
  const { data: cliRow, error: cErr } = await sb1
    .from('clients')
    .insert({ workspace_id: ws1, name: 'B12 Client', industry: 'Design', status: 'active', contact_email: 'c@b12.dev' })
    .select('id')
    .single();
  assert(!cErr && cliRow?.id, `clients insert failed: ${cErr?.message}`);

  const { data: delRow, error: dErr } = await sb1
    .from('deliverables')
    .insert({ workspace_id: ws1, client_id: cliRow.id, project_id: projId, title: 'B12 Deliv', client_name: 'B12 Client', status: 'Doing' })
    .select('id')
    .single();
  assert(!dErr && delRow?.id, `deliverables insert failed: ${dErr?.message}`);

  const { data: subId, error: subErr } = await sb1.rpc('submit_deliverable_for_review', {
    p_deliverable_id: delRow.id,
    p_asset_ids: [],
    p_summary: 'Ready',
  });
  assert(!subErr && subId, `submit_deliverable_for_review failed: ${subErr?.message}`);

  // 6. Analyze: telemetry & loopback_insights are server-generated (authenticated SELECT only; direct INSERT denied)
  const { error: forgeErr } = await sb1.from('workspace_telemetry_events').insert({
    workspace_id: ws1,
    entity_type: 'deliverable',
    entity_id: delRow.id,
    event_type: 'stage_transition',
  });
  assert(Boolean(forgeErr), 'direct authenticated telemetry insert denied');

  const { data: telRows, error: telSelErr } = await sb1.from('workspace_telemetry_events').select('id').eq('workspace_id', ws1);
  assert(!telSelErr && Array.isArray(telRows), `u1 can read own workspace telemetry: ${telSelErr?.message}`);

  const { data: u2Tel } = await sb2.from('workspace_telemetry_events').select('id').eq('workspace_id', ws1);
  assert((u2Tel?.length ?? 0) === 0, 'u2 cannot read u1 workspace telemetry');

  const { data: u2Insights } = await sb2.from('loopback_insights').select('*').eq('workspace_id', ws1);
  assert((u2Insights?.length ?? 0) === 0, 'u2 cannot read u1 analyze insights');

  console.log('BATCH 12 FIVE-MODULE SUPABASE INTEGRATION TESTS: ALL 6 MODULE GROUPS PASSED');
  passed = true;
} finally {
  try {
    for (const uid of [u1, u2]) {
      if (uid) {
        await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
          method: 'DELETE',
          headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
        });
      }
    }
  } catch {}
  try { await vite.close(); } catch {}
  if (!passed) process.exitCode = 1;
}
