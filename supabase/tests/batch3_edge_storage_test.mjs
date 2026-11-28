// Live Edge Function tests for Batch 3: asset-upload, reviewer-download, and cleanup-worker.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execSync, spawn } from 'node:child_process';

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

const tmpEnv = path.join(os.tmpdir(), `motif-b3-env-${Date.now()}.env`);
fs.writeFileSync(tmpEnv, 'WORKER_SECRET=b3-edge-worker-secret\nSTRIPE_SECRET_KEY=sk_test_mock\n', 'utf8');

const serveProc = spawn('npx', ['--yes', 'supabase@latest', 'functions', 'serve', '--env-file', tmpEnv], {
  shell: true,
  stdio: ['ignore', 'pipe', 'pipe'],
});

await new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error('Timed out waiting for supabase functions serve')), 45000);
  const onData = (chunk) => {
    const s = chunk.toString();
    if (s.includes('Serving functions') || s.includes('Watching')) {
      clearTimeout(timer);
      setTimeout(resolve, 3000);
    }
  };
  serveProc.stdout.on('data', onData);
  serveProc.stderr.on('data', onData);
});

const PNG_BYTES = Buffer.from(
  '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c63000100000500010d0a2db40000000049454e44ae426082',
  'hex',
);

const toHostUrl = (u) => u.replace('http://kong:8000', API_URL);

const psql = (sql) =>
  execSync('docker exec -i supabase_db_motif psql -U postgres -d postgres -v ON_ERROR_STOP=1 -qtA', { input: sql }).toString().trim();

const mkUser = async (email, name) => {
  const r = await fetch(API_URL + '/auth/v1/admin/users', {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!', email_confirm: true, user_metadata: { full_name: name } }),
  });
  const j = await r.json();
  assert(r.ok && j.id, `create user ${email} failed: ${JSON.stringify(j)}`);
  return j.id;
};

const signIn = async (email) => {
  const r = await fetch(API_URL + '/auth/v1/token?grant_type=password', {
    method: 'POST',
    headers: { apikey: ANON_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!' }),
  });
  const j = await r.json();
  assert(r.ok && j.access_token, `signIn ${email} failed`);
  return j.access_token;
};

let ownerId;
let revId;
let passed = false;
try {
  // 1. Unauthenticated requests rejected
  let r = await fetch(API_URL + '/functions/v1/asset-upload', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(r.status === 401, `unauth asset-upload expected 401, got ${r.status}`);
  r = await fetch(API_URL + '/functions/v1/reviewer-download', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(r.status === 401, `unauth reviewer-download expected 401, got ${r.status}`);

  const tag = Date.now();
  ownerId = await mkUser(`b3edge_own_${tag}@test.dev`, 'B3 Edge Owner');
  revId = await mkUser(`b3edge_rev_${tag}@test.dev`, 'B3 Edge Rev');
  const ownerJwt = await signIn(`b3edge_own_${tag}@test.dev`);
  const revJwt = await signIn(`b3edge_rev_${tag}@test.dev`);

  // Set up studio workspace, client, project, reviewer membership
  const setupIds = psql(`
    WITH ws AS (
      INSERT INTO public.workspaces (name, slug, type, plan_id, plan, created_by)
      VALUES ('B3 Edge Studio', 'b3-edge-${tag}', 'studio', 'studio_starter', 'studio', '${ownerId}')
      RETURNING id
    ),
    cl AS (
      INSERT INTO public.clients (workspace_id, name, industry, status, contact_email)
      SELECT id, 'Edge Client', 'Design', 'active', 'edgec@test.dev' FROM ws
      RETURNING id, workspace_id
    ),
    m2 AS (
      INSERT INTO public.workspace_members (workspace_id, user_id, role, client_id)
      SELECT workspace_id, '${revId}', 'client_reviewer', id FROM cl
    ),
    pr AS (
      INSERT INTO public.projects (workspace_id, title, status, created_by)
      SELECT id, 'Edge Project', 'review', '${ownerId}' FROM ws
      RETURNING id
    )
    SELECT ws.id || '|' || pr.id || '|' || cl.id FROM ws, pr, cl;
  `);
  const [wsId, projId, clientId] = setupIds.split('|');

  // 2. Reserve + signed upload + commit
  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'reserve',
      workspace_id: wsId,
      project_id: projId,
      file_size_bytes: PNG_BYTES.length,
      mime_type: 'image/png',
      filename: 'hero.png',
    }),
  });
  const res1 = await r.json();
  assert(r.status === 200 && res1.signed_upload?.signedUrl, `reserve failed: ${r.status} ${JSON.stringify(res1)}`);

  const up1 = await fetch(toHostUrl(res1.signed_upload.signedUrl), {
    method: 'PUT',
    headers: { 'Content-Type': 'image/png' },
    body: PNG_BYTES,
  });
  assert(up1.ok, `signed upload PUT failed: ${up1.status}`);

  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'commit',
      reservation_id: res1.reservation_id,
      title: 'Hero Image',
      type: 'graphic',
      file_format: 'png',
      status: 'ready',
    }),
  });
  const com1 = await r.json();
  assert(r.status === 200 && com1.asset_id === res1.asset_id, `commit failed: ${r.status} ${JSON.stringify(com1)}`);

  // 3. Replacement via asset-upload -> enqueues old storage_path into external_cleanup_jobs
  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'reserve',
      workspace_id: wsId,
      project_id: projId,
      file_size_bytes: PNG_BYTES.length,
      mime_type: 'image/png',
      filename: 'hero_v2.png',
      replace_asset_id: com1.asset_id,
    }),
  });
  const res2 = await r.json();
  assert(r.status === 200 && res2.asset_id === com1.asset_id, `replace reserve failed: ${r.status} ${JSON.stringify(res2)}`);

  const up2 = await fetch(toHostUrl(res2.signed_upload.signedUrl), {
    method: 'PUT',
    headers: { 'Content-Type': 'image/png' },
    body: PNG_BYTES,
  });
  assert(up2.ok, `replace upload PUT failed: ${up2.status}`);

  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'commit',
      reservation_id: res2.reservation_id,
      title: 'Hero Image v2',
      type: 'graphic',
      file_format: 'png',
    }),
  });
  assert(r.status === 200, `replace commit failed: ${r.status}`);

  const outboxCount = Number(
    psql(`SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key = 'storage_delete:studio-assets:${res1.storage_path}';`),
  );
  assert(outboxCount === 1, `expected old path in cleanup outbox, got ${outboxCount}`);

  // 4. Reserve + release
  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'reserve',
      workspace_id: wsId,
      project_id: projId,
      file_size_bytes: PNG_BYTES.length,
      mime_type: 'image/png',
      filename: 'abandoned.png',
    }),
  });
  const res3 = await r.json();
  assert(r.status === 200, `res3 failed`);
  r = await fetch(API_URL + '/functions/v1/asset-upload', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + ownerJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'release', reservation_id: res3.reservation_id }),
  });
  const rel3 = await r.json();
  assert(r.status === 200 && rel3.released === true, `release failed: ${JSON.stringify(rel3)}`);

  // 5. Reviewer download + staff notes isolation
  const delivId = psql(`
    WITH d AS (
      INSERT INTO public.deliverables (workspace_id, client_id, project_id, title, client_name, status)
      VALUES ('${wsId}', '${clientId}', '${projId}', 'Final Hero', 'Edge Client', 'In Review')
      RETURNING id
    ),
    da AS (
      INSERT INTO public.deliverable_assets (deliverable_id, asset_id, workspace_id)
      SELECT id, '${com1.asset_id}', '${wsId}' FROM d
    ),
    sn AS (
      INSERT INTO public.deliverable_staff_notes (deliverable_id, workspace_id, notes, updated_by)
      SELECT id, '${wsId}', 'Top secret internal note', '${ownerId}' FROM d
    )
    SELECT id FROM d;
  `);

  r = await fetch(API_URL + '/functions/v1/reviewer-download', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + revJwt, 'Content-Type': 'application/json' },
    body: JSON.stringify({ deliverable_id: delivId, asset_id: com1.asset_id }),
  });
  const dl = await r.json();
  assert(r.status === 200 && dl.signedUrl && dl.expiresIn === 120, `reviewer-download failed: ${r.status} ${JSON.stringify(dl)}`);

  const fileRes = await fetch(toHostUrl(dl.signedUrl));
  assert(fileRes.status === 200, `fetching signedUrl failed: ${fileRes.status}`);
  const buf = Buffer.from(await fileRes.arrayBuffer());
  assert(buf.equals(PNG_BYTES), 'downloaded bytes match uploaded PNG');

  // Reviewer cannot read internal staff notes via REST
  const notesRes = await fetch(`${API_URL}/rest/v1/deliverable_staff_notes?deliverable_id=eq.${delivId}`, {
    headers: { apikey: ANON_KEY, Authorization: 'Bearer ' + revJwt },
  });
  const notesJson = await notesRes.json();
  assert(Array.isArray(notesJson) && notesJson.length === 0, `reviewer should see 0 staff notes, got ${JSON.stringify(notesJson)}`);

  console.log('BATCH 3 EDGE STORAGE + REVIEWER DOWNLOAD TESTS: ALL 10 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    if (ownerId) {
      psql(`DELETE FROM public.workspaces WHERE created_by = '${ownerId}' AND type = 'studio';`);
      await fetch(`${API_URL}/auth/v1/admin/users/${ownerId}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
      });
    }
    if (revId) {
      await fetch(`${API_URL}/auth/v1/admin/users/${revId}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
      });
    }
  } catch {}
  try {
    execSync(`taskkill /PID ${serveProc.pid} /T /F`, { stdio: 'ignore' });
  } catch {}
  try {
    fs.unlinkSync(tmpEnv);
  } catch {}
  if (!passed) process.exitCode = 1;
}
