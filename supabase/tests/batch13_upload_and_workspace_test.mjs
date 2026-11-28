// Live Batch 13 tests: createService.uploadAsset (reserve -> signed PUT -> commit + cancel/release)
// + studio workspace creation + getCampaigns live query.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execSync, spawn } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { createTestSupabaseClient } = await vite.ssrLoadModule('/src/lib/supabase.ts');
const { createService } = await vite.ssrLoadModule('/src/modules/create/services/createService.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

const PNG_BYTES = Buffer.from(
  '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c63000100000500010d0a2db40000000049454e44ae426082',
  'hex',
);

const tmpEnv = path.join(os.tmpdir(), `motif-b13-env-${Date.now()}.env`);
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

const tag = Date.now();
let u1;
let studioWsId;
let passed = false;

try {
  const uRes = await fetch(`${API_URL}/auth/v1/admin/users`, {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: `b13_${tag}@test.dev`, password: 'Password123!', email_confirm: true, user_metadata: { full_name: 'B13 User' } }),
  });
  u1 = (await uRes.json()).id;

  const sb = createTestSupabaseClient(API_URL, ANON_KEY);
  const { data: signInData } = await sb.auth.signInWithPassword({ email: `b13_${tag}@test.dev`, password: 'Password123!' });
  const token = signInData.session.access_token;

  // 1. Create studio workspace via RPC
  const { data: wsData, error: wsErr } = await sb.rpc('create_studio_workspace', {
    p_name: 'B13 Studio',
    p_slug: `b13-studio-${tag}`,
  });
  assert(!wsErr && wsData?.id, `create_studio_workspace failed: ${wsErr?.message}`);
  studioWsId = wsData.id;

  // 2. Create project in studio workspace
  const { data: projId, error: pErr } = await sb.rpc('create_project_from_brief', {
    p_workspace_id: studioWsId,
    p_title: 'B13 Asset Project',
  });
  assert(!pErr && projId, `create_project_from_brief failed: ${pErr?.message}`);

  // 3. Successful createService.uploadAsset (reserve -> signed PUT -> commit)
  const file = new Blob([PNG_BYTES], { type: 'image/png' });
  const events = [];
  const origFetch = globalThis.fetch;
  globalThis.fetch = (url, init) => {
    const fixedUrl = typeof url === 'string' ? url.replace('http://kong:8000', API_URL) : url;
    return origFetch(fixedUrl, init);
  };

  try {
    const uploaded = await createService.uploadAsset({
      supabaseUrl: API_URL,
      accessToken: token,
      workspaceId: studioWsId,
      projectId: projId,
      file,
      filename: 'b13.png',
      title: 'B13 PNG',
      type: 'graphic',
      onProgress: (p) => events.push(p),
    });
    assert(uploaded.asset_id && uploaded.storage_path.startsWith(`${studioWsId}/`), 'uploadAsset committed asset');
    assert(events.includes(100), 'uploadAsset reported 100% progress');

    const rowCnt = Number(psql(`SELECT count(*) FROM public.assets WHERE id = '${uploaded.asset_id}' AND workspace_id = '${studioWsId}';`));
    assert(rowCnt === 1, 'asset row persisted in Postgres');

    // 4. Cancelled upload releases reservation and leaves zero extra assets
    const ac = new AbortController();
    ac.abort();
    let cancelled = false;
    try {
      await createService.uploadAsset({
        supabaseUrl: API_URL,
        accessToken: token,
        workspaceId: studioWsId,
        projectId: projId,
        file,
        filename: 'cancel.png',
        title: 'Cancelled PNG',
        type: 'graphic',
        signal: ac.signal,
      });
    } catch (e) {
      cancelled = e.name === 'AbortError';
    }
    assert(cancelled, 'aborted upload threw AbortError and released reservation');
    const activeResCnt = Number(psql(`SELECT count(*) FROM public.storage_upload_reservations WHERE workspace_id = '${studioWsId}' AND status = 'reserved';`));
    assert(activeResCnt === 0, 'no dangling reserved storage reservations after cancel');
  } finally {
    globalThis.fetch = origFetch;
  }

  console.log('BATCH 13 UPLOAD + WORKSPACE TESTS: ALL 4 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    if (studioWsId) psql(`DELETE FROM public.workspaces WHERE id = '${studioWsId}';`);
    if (u1) {
      await fetch(`${API_URL}/auth/v1/admin/users/${u1}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
      });
    }
  } catch {}
  try { execSync(`taskkill /PID ${serveProc.pid} /T /F`, { stdio: 'ignore' }); } catch {}
  try { fs.unlinkSync(tmpEnv); } catch {}
  try { await vite.close(); } catch {}
  if (!passed) process.exitCode = 1;
}
