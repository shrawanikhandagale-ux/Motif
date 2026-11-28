// Live Edge Function tests for Batch 8: account-export and account-delete.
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

const toHostUrl = (u) => u.replace('http://kong:8000', API_URL);
const PNG_BYTES = Buffer.from(
  '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c63000100000500010d0a2db40000000049454e44ae426082',
  'hex',
);

const tmpEnv = path.join(os.tmpdir(), `motif-b8-env-${Date.now()}.env`);
fs.writeFileSync(tmpEnv, 'ALLOWED_ORIGIN=http://localhost:5173\n', 'utf8');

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

const psql = (sql) =>
  execSync('docker exec -i supabase_db_motif psql -U postgres -d postgres -v ON_ERROR_STOP=1 -qtA', { input: sql }).toString().trim();

const mkUser = async (email, name) => {
  const r = await fetch(API_URL + '/auth/v1/admin/users', {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!', email_confirm: true, user_metadata: { full_name: name } }),
  });
  return (await r.json()).id;
};

const signIn = async (email) => {
  const r = await fetch(API_URL + '/auth/v1/token?grant_type=password', {
    method: 'POST',
    headers: { apikey: ANON_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!' }),
  });
  return (await r.json()).access_token;
};

const tag = Date.now();
let u1;
let u2;
let studioWsId;
let passed = false;
try {
  // 1. Unauthenticated rejected
  let r = await fetch(`${API_URL}/functions/v1/account-export`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(r.status === 401, `unauth export expected 401, got ${r.status}`);
  r = await fetch(`${API_URL}/functions/v1/account-delete`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert(r.status === 401, `unauth delete expected 401, got ${r.status}`);

  u1 = await mkUser(`b8e1_${tag}@test.dev`, 'B8 E1');
  u2 = await mkUser(`b8e2_${tag}@test.dev`, 'B8 E2');
  const jwt1 = await signIn(`b8e1_${tag}@test.dev`);
  const persWsId = psql(`SELECT id FROM public.workspaces WHERE created_by = '${u1}' AND type = 'personal';`);

  // Create a studio workspace owned by u1 with u2 as member + upload a real asset via asset-upload
  studioWsId = psql(`
    WITH ws AS (
      INSERT INTO public.workspaces (name, slug, type, created_by)
      VALUES ('B8 Edge Studio', 'b8-edge-${tag}', 'studio', '${u1}')
      RETURNING id
    ),
    m2 AS (
      INSERT INTO public.workspace_members (workspace_id, user_id, role)
      SELECT id, '${u2}', 'member' FROM ws
    ),
    pr AS (
      INSERT INTO public.projects (workspace_id, title, status, created_by)
      SELECT id, 'Exportable Proj', 'in_progress', '${u1}' FROM ws
      RETURNING id
    )
    SELECT ws.id || '|' || pr.id FROM ws, pr;
  `);
  const [stWs, projId] = studioWsId.split('|');
  studioWsId = stWs;

  // Upload asset via Batch 3 asset-upload
  r = await fetch(`${API_URL}/functions/v1/asset-upload`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      action: 'reserve',
      workspace_id: studioWsId,
      project_id: projId,
      file_size_bytes: PNG_BYTES.length,
      mime_type: 'image/png',
      filename: 'export.png',
    }),
  });
  const resUp = await r.json();
  await fetch(toHostUrl(resUp.signed_upload.signedUrl), { method: 'PUT', headers: { 'Content-Type': 'image/png' }, body: PNG_BYTES });
  await fetch(`${API_URL}/functions/v1/asset-upload`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'commit', reservation_id: resUp.reservation_id, title: 'Export PNG', type: 'graphic', file_format: 'png' }),
  });

  // 2. Authorized account-export returns JSON + 300s signed_url (no raw storage_path)
  r = await fetch(`${API_URL}/functions/v1/account-export`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: studioWsId }),
  });
  const exp = await r.json();
  assert(r.status === 200 && exp.assets?.length === 1, `export failed: ${r.status} ${JSON.stringify(exp)}`);
  assert(exp.assets[0].signed_url && exp.assets[0].expires_in === 300 && !('storage_path' in exp.assets[0]), 'signed_url minted without exposing storage_path');
  const dlRes = await fetch(toHostUrl(exp.assets[0].signed_url));
  assert(dlRes.status === 200 && Buffer.from(await dlRes.arrayBuffer()).equals(PNG_BYTES), 'exported signed_url downloads exact asset bytes');

  // 3. account-delete with wrong password -> 401
  r = await fetch(`${API_URL}/functions/v1/account-delete`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ password: 'WrongPassword!', idempotency_key: `del1-${tag}` }),
  });
  assert(r.status === 401, `wrong password expected 401, got ${r.status}`);

  // 4. Sole-owner studio blocks deletion (409)
  r = await fetch(`${API_URL}/functions/v1/account-delete`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ password: 'Password123!', idempotency_key: `del1-${tag}` }),
  });
  assert(r.status === 409, `sole owner delete expected 409, got ${r.status}`);

  // 5. Transfer studio ownership to u2 + create personal listing -> delete succeeds, studio survives, personal listing unpublished
  psql(`
    BEGIN;
    INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, is_published)
    VALUES ('${persWsId}', '${u1}', 'Pers Listing', 'pers-b8-${tag}', 't', 'd', 'template', true);
    INSERT INTO public.marketplace_listings (workspace_id, seller_id, title, slug, tagline, description, category, is_published)
    VALUES ('${studioWsId}', '${u1}', 'Studio Listing', 'studio-b8-${tag}', 't', 'd', 'template', true);
    SELECT set_config('request.jwt.claims', json_build_object('sub', '${u1}', 'email', 'b8e1_${tag}@test.dev', 'role', 'authenticated')::text, true);
    SELECT set_config('role', 'authenticated', true);
    SELECT public.transfer_workspace_ownership('${studioWsId}', '${u2}');
    COMMIT;
  `);

  r = await fetch(`${API_URL}/functions/v1/account-delete`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${jwt1}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ password: 'Password123!', idempotency_key: `del2-${tag}` }),
  });
  const delOk = await r.json();
  assert(r.status === 200 && delOk.deleted === true, `account-delete failed: ${r.status} ${JSON.stringify(delOk)}`);

  // Verify studio + studio listing survived, personal workspace deleted, privacy_audit_logs retained
  assert(psql(`SELECT count(*) FROM public.workspaces WHERE id = '${studioWsId}';`) === '1', 'continuing studio survived');
  assert(psql(`SELECT is_published::text FROM public.marketplace_listings WHERE slug = 'studio-b8-${tag}';`) === 'true', 'studio listing survived');
  assert(psql(`SELECT count(*) FROM public.workspaces WHERE id = '${persWsId}';`) === '0', 'personal workspace deleted');
  assert(Number(psql(`SELECT count(*) FROM public.privacy_audit_logs WHERE user_id = '${u1}' AND action = 'account_delete_completed';`)) === 1, 'privacy audit log retained after deletion');

  console.log('BATCH 8 EDGE EXPORT + ACCOUNT DELETE TESTS: ALL 5 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    if (studioWsId) psql(`DELETE FROM public.workspaces WHERE id = '${studioWsId}';`);
    if (u2) {
      await fetch(`${API_URL}/auth/v1/admin/users/${u2}`, {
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
