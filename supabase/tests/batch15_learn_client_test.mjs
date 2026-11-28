// Batch 15: Learn Catalogue, MDN Search API, Progress & User Isolation Test
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { createTestSupabaseClient } = await vite.ssrLoadModule('/src/lib/supabase.ts');
const { learnService } = await vite.ssrLoadModule('/src/modules/learn/services/learnService.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (cond, msg) => {
  if (!cond) throw new Error('FAIL: ' + msg);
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
  u1 = await mkUser(`b15_u1_${tag}@test.dev`, 'B15 User 1');
  u2 = await mkUser(`b15_u2_${tag}@test.dev`, 'B15 User 2');

  const sb1 = createTestSupabaseClient(API_URL, ANON_KEY);
  const sb2 = createTestSupabaseClient(API_URL, ANON_KEY);

  await sb1.auth.signInWithPassword({ email: `b15_u1_${tag}@test.dev`, password: 'Password123!' });
  await sb2.auth.signInWithPassword({ email: `b15_u2_${tag}@test.dev`, password: 'Password123!' });

  // 1. Verify populated Learn catalogue tables via authenticated client
  const [skillsRes, pathsRes, lessonsRes, briefsRes, delivRes, resourcesRes] = await Promise.all([
    sb1.from('skills').select('*'),
    sb1.from('paths').select('*'),
    sb1.from('lessons').select('*'),
    sb1.from('briefs').select('*'),
    sb1.from('brief_deliverables').select('*'),
    sb1.from('resources').select('*'),
  ]);

  assert(!skillsRes.error && (skillsRes.data?.length ?? 0) >= 20, 'skills catalogue >= 20');
  assert(!pathsRes.error && (pathsRes.data?.length ?? 0) >= 5, 'paths catalogue >= 5');
  assert(!lessonsRes.error && (lessonsRes.data?.length ?? 0) >= 15, 'lessons catalogue >= 15');
  assert(!briefsRes.error && (briefsRes.data?.length ?? 0) >= 5, 'briefs catalogue >= 5');
  assert(!delivRes.error && (delivRes.data?.length ?? 0) >= 15, 'brief_deliverables catalogue >= 15');
  assert(!resourcesRes.error && (resourcesRes.data?.length ?? 0) >= 18, 'resources catalogue >= 18');

  for (const r of (resourcesRes.data ?? []).filter((row) => !['res-brief-template', 'res-type-specimen'].includes(String(row.id)))) {
    assert(typeof r.external_url === 'string' && r.external_url.startsWith('https://'), `valid https URL for ${r.id}`);
    assert(typeof r.provider_name === 'string' && r.provider_name.length > 0, `provider_name set for ${r.id}`);
  }

  for (const p of (pathsRes.data ?? []).filter((row) => String(row.id).startsWith('path-'))) {
    assert(Boolean(p.difficulty), `difficulty set for ${p.id}`);
    assert(Array.isArray(p.learning_outcomes) && p.learning_outcomes.length > 0, `learning_outcomes set for ${p.id}`);
    assert(Array.isArray(p.prerequisites) && p.prerequisites.length > 0, `prerequisites set for ${p.id}`);
  }

  // 2. Verify MDN Web Docs Search API integration + graceful fallback
  const mdnEmpty = await learnService.searchMdnDocs('   ');
  assert(Array.isArray(mdnEmpty) && mdnEmpty.length === 0, 'empty query returns []');

  const mdnFail = await learnService.searchMdnDocs('grid', async () => {
    throw new Error('Simulated offline error');
  });
  assert(Array.isArray(mdnFail) && mdnFail.length === 0, 'network error falls back gracefully to []');

  const mdnMockOk = await learnService.searchMdnDocs('flexbox', async () => ({
    ok: true,
    json: async () => ({
      documents: [
        {
          mdn_url: '/en-US/docs/Web/CSS/CSS_flexible_box_layout',
          slug: 'Web/CSS/CSS_flexible_box_layout',
          title: 'CSS flexible box layout',
          summary: 'CSS Flexible Box Layout is a module of CSS.',
        },
      ],
    }),
  }));
  assert(mdnMockOk.length === 1 && mdnMockOk[0].externalUrl === 'https://developer.mozilla.org/en-US/docs/Web/CSS/CSS_flexible_box_layout', 'MDN mapper builds canonical URL');

  const mdnLive = await learnService.searchMdnDocs('css grid');
  assert(Array.isArray(mdnLive), 'live MDN search returns array without throwing');
  if (mdnLive.length > 0) {
    assert(mdnLive[0].externalUrl?.startsWith('https://developer.mozilla.org/'), 'live MDN result has canonical MDN URL');
  }

  // 3. Verify saving resources, lesson progress persistence, and cross-user isolation
  const sampleResId = (resourcesRes.data ?? []).find((r) => String(r.external_url || '').startsWith('https://'))?.id;
  const sampleLesson = (lessonsRes.data ?? [])[0];
  assert(Boolean(sampleResId) && Boolean(sampleLesson), 'found sample resource and lesson for progress test');

  const saveIns = await sb1.from('user_saved_resources').insert({ user_id: u1, resource_id: sampleResId });
  assert(!saveIns.error, 'u1 can save resource');

  const progIns = await sb1.from('user_progress').insert({ user_id: u1, entity_id: sampleLesson.id, entity_type: 'lesson' });
  assert(!progIns.error, 'u1 can record lesson progress');

  const u1Saved = await sb1.from('user_saved_resources').select('*');
  assert((u1Saved.data?.length ?? 0) === 1, 'u1 sees 1 saved resource');

  const u2Saved = await sb2.from('user_saved_resources').select('*');
  assert((u2Saved.data?.length ?? 0) === 0, 'u2 cannot see u1 saved resources');

  const u2Prog = await sb2.from('user_progress').select('*');
  assert((u2Prog.data?.length ?? 0) === 0, 'u2 cannot see u1 lesson progress');

  const unsaveDel = await sb1.from('user_saved_resources').delete().eq('user_id', u1).eq('resource_id', sampleResId);
  assert(!unsaveDel.error, 'u1 can unsave resource');

  passed = true;
  console.log('BATCH 15 LEARN CLIENT TEST PASSED');
} finally {
  if (u1) await fetch(`${API_URL}/auth/v1/admin/users/${u1}`, { method: 'DELETE', headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` } });
  if (u2) await fetch(`${API_URL}/auth/v1/admin/users/${u2}`, { method: 'DELETE', headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` } });
  await vite.close();
  process.exit(passed ? 0 : 1);
}
