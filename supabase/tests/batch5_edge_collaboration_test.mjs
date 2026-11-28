// Local mock Resend + live send-workspace-invitation Edge Function test suite.
import http from 'node:http';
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

let resendMode = 'ok'; // 'ok' | '500' | '422'
const sentEmails = [];
const mockResend = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    if (resendMode === '422') {
      res.writeHead(422, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ message: 'invalid recipient domain' }));
      return;
    }
    if (resendMode === '500') {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ message: 'mock resend outage' }));
      return;
    }
    sentEmails.push(JSON.parse(body));
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ id: `email_${sentEmails.length}` }));
  });
});

await new Promise((resolve) => mockResend.listen(18926, '0.0.0.0', resolve));

const WORKER_SECRET = 'b5-invite-worker-secret';
const tmpEnv = path.join(os.tmpdir(), `motif-b5-env-${Date.now()}.env`);
fs.writeFileSync(
  tmpEnv,
  [
    `WORKER_SECRET=${WORKER_SECRET}`,
    'RESEND_API_KEY=re_test_mock_b5',
    'RESEND_API_BASE=http://host.docker.internal:18926',
    'RESEND_FROM_EMAIL=MOTIF <noreply@motif.test>',
    'ALLOWED_ORIGIN=http://localhost:5173',
  ].join('\n'),
  'utf8',
);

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
  const j = await r.json();
  assert(r.ok && j.id, `create user failed`);
  return j.id;
};

const signIn = async (email) => {
  const r = await fetch(API_URL + '/auth/v1/token?grant_type=password', {
    method: 'POST',
    headers: { apikey: ANON_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email, password: 'Password123!' }),
  });
  return (await r.json()).access_token;
};

const runTag = Date.now();
let ownerId;
let memId;
let inviteeId;
let wsId;
let passed = false;
try {
  // 1. Unauthenticated rejected (401)
  let r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: '00000000-0000-0000-0000-000000000000', email: 'a@b.com', role: 'member' }),
  });
  assert(r.status === 401, `unauth expected 401, got ${r.status}`);

  ownerId = await mkUser(`b5e_own_${runTag}@test.dev`, 'B5 Edge Own');
  memId = await mkUser(`b5e_mem_${runTag}@test.dev`, 'B5 Edge Mem');
  inviteeId = await mkUser(`b5e_inv_${runTag}@test.dev`, 'B5 Edge Inv');
  const ownJwt = await signIn(`b5e_own_${runTag}@test.dev`);
  const memJwt = await signIn(`b5e_mem_${runTag}@test.dev`);

  wsId = psql(`
    WITH ws AS (
      INSERT INTO public.workspaces (name, slug, type, created_by)
      VALUES ('B5 <script>Studio</script>', 'b5-edge-${runTag}', 'studio', '${ownerId}')
      RETURNING id
    ),
    m2 AS (
      INSERT INTO public.workspace_members (workspace_id, user_id, role)
      SELECT id, '${memId}', 'member' FROM ws
    )
    SELECT id FROM ws;
  `);

  // 2. Non-owner/admin (member) rejected (403)
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${memJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: wsId, email: `b5e_inv_${runTag}@test.dev`, role: 'member' }),
  });
  assert(r.status === 403, `member invite expected 403, got ${r.status}`);

  // 3. Invalid email rejected (400)
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: wsId, email: 'bad-email', role: 'member' }),
  });
  assert(r.status === 400, `invalid email expected 400, got ${r.status}`);

  // 4. Immediate Resend success -> sent, invite_token cleared
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: wsId, email: `b5e_inv_${runTag}@test.dev`, role: 'member' }),
  });
  const ok1 = await r.json();
  assert(r.status === 200 && ok1.queued === true && ok1.delivery === 'sent', `immediate send failed: ${r.status} ${JSON.stringify(ok1)}`);
  assert(sentEmails.length === 1 && sentEmails[0].html.includes('/invitations?token='), 'mock Resend received invite email with token');
  assert(sentEmails[0].html.includes('&lt;script&gt;Studio&lt;/script&gt;') && !sentEmails[0].html.includes('<script>'), 'workspaceName HTML-escaped in email');
  const row1 = psql(`SELECT status || '|' || coalesce(invite_token, 'NULL') FROM public.invitation_email_jobs WHERE id = '${ok1.job_id}';`);
  assert(row1 === 'sent|NULL', `expected sent|NULL, got ${row1}`);

  // 4b. Permanent Resend 422 error -> failed immediately, invite_token cleared, no retry
  resendMode = '422';
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: wsId, email: `b5e_perm_${runTag}@test.dev`, role: 'collaborator' }),
  });
  const perm = await r.json();
  assert(r.status === 200 && perm.delivery === 'failed', `permanent 422 expected delivery=failed, got ${JSON.stringify(perm)}`);
  const rowPerm = psql(`SELECT status || '|' || attempts || '|' || coalesce(invite_token, 'NULL') FROM public.invitation_email_jobs WHERE id = '${perm.job_id}';`);
  assert(rowPerm === 'failed|1|NULL', `expected failed|1|NULL, got ${rowPerm}`);

  // 5. Resend failure -> queued in outbox with backoff, then retried via worker mode
  resendMode = '500';
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ workspace_id: wsId, email: `b5e_retry_${runTag}@test.dev`, role: 'collaborator' }),
  });
  const q2 = await r.json();
  assert(r.status === 200 && q2.queued === true && q2.delivery === 'queued', `queued fallback failed: ${r.status} ${JSON.stringify(q2)}`);
  const row2 = psql(`SELECT status || '|' || attempts FROM public.invitation_email_jobs WHERE id = '${q2.job_id}';`);
  assert(row2 === 'pending|1', `expected pending|1, got ${row2}`);

  // Wrong worker secret -> 403
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { 'x-worker-secret': 'wrong-secret', 'Content-Type': 'application/json' },
    body: '{}',
  });
  assert(r.status === 403, `wrong worker secret expected 403, got ${r.status}`);

  // Make retryable immediately and drain with valid worker secret -> sent
  resendMode = 'ok';
  psql(`UPDATE public.invitation_email_jobs SET next_run_at = now() - interval '1 second' WHERE id = '${q2.job_id}';`);
  r = await fetch(`${API_URL}/functions/v1/send-workspace-invitation`, {
    method: 'POST',
    headers: { 'x-worker-secret': WORKER_SECRET, 'Content-Type': 'application/json' },
    body: '{}',
  });
  const drain = await r.json();
  assert(r.status === 200 && drain.claimed === 1 && drain.failed === 0, `worker drain failed: ${JSON.stringify(drain)}`);
  assert(sentEmails.length === 2, 'mock Resend received 2nd email via worker retry');

  console.log('BATCH 5 EDGE COLLABORATION + RESEND OUTBOX TESTS: ALL 7 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    if (wsId) psql(`DELETE FROM public.workspaces WHERE id = '${wsId}';`);
    for (const uid of [ownerId, memId, inviteeId].filter(Boolean)) {
      await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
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
  mockResend.close();
  if (!passed) process.exitCode = 1;
}
