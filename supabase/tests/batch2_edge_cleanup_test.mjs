// Local mock Stripe + local Storage + live cleanup-worker Edge Function test suite.
// Spawns `supabase functions serve --env-file <tmpEnv>` + local mock Stripe HTTP server on port 18924.
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execSync, spawn } from 'node:child_process';

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

const stripeCalls = [];
let stripeMockMode = 'ok'; // 'ok' | '404' | '500'

const mockStripe = http.createServer((req, res) => {
  stripeCalls.push({ method: req.method, url: req.url });
  if (stripeMockMode === '500') {
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'mock stripe failure' } }));
    return;
  }
  if (stripeMockMode === '404') {
    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'No such subscription' } }));
    return;
  }
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ id: req.url?.split('/').pop(), status: 'canceled' }));
});

await new Promise((resolve) => mockStripe.listen(18924, '0.0.0.0', resolve));

const WORKER_SECRET = 'test-cleanup-worker-secret-batch2';
const tmpEnv = path.join(os.tmpdir(), `motif-cleanup-env-${Date.now()}.env`);
fs.writeFileSync(
  tmpEnv,
  [
    `WORKER_SECRET=${WORKER_SECRET}`,
    'STRIPE_SECRET_KEY=sk_test_mock_only',
    'STRIPE_API_BASE=http://host.docker.internal:18924',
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

const invokeWorker = (secretHeader) => {
  const headers = { 'Content-Type': 'application/json' };
  if (secretHeader !== undefined) headers['x-worker-secret'] = secretHeader;
  return fetch(`${API_URL}/functions/v1/cleanup-worker`, {
    method: 'POST',
    headers,
    body: '{}',
  });
};

const runTag = `b2_${Date.now()}`;
const studioPath = `${runTag}/asset.png`;
const avatarPrefix = `${runTag}_user`;
const avatarPath = `${avatarPrefix}/avatar.png`;

let passed = false;
try {
  // Drain any leftover pending jobs from earlier test runs (e.g. test user cleanup)
  psql(`DELETE FROM public.external_cleanup_jobs WHERE status IN ('pending', 'processing') OR dedupe_key LIKE 'test:%' OR dedupe_key LIKE '%${runTag}%';`);

  // 1. Missing worker secret -> 403
  let r = await invokeWorker(undefined);
  assert(r.status === 403, `missing secret expected 403, got ${r.status}`);

  // 2. Incorrect worker secret -> 403
  r = await invokeWorker('wrong-secret');
  assert(r.status === 403, `wrong secret expected 403, got ${r.status}`);

  // 3. Correct secret on empty queue -> 200, claimed: 0, failed: 0
  r = await invokeWorker(WORKER_SECRET);
  assert(r.status === 200, `empty queue expected 200, got ${r.status}`);
  let body = await r.json();
  assert(body.claimed === 0 && body.failed === 0, `empty queue expected claimed=0,failed=0, got ${JSON.stringify(body)}`);

  // Upload local test objects to local Storage (avatars + studio-assets)
  for (const [bucket, objPath] of [
    ['studio-assets', studioPath],
    ['avatars', avatarPath],
  ]) {
    const up = await fetch(`${API_URL}/storage/v1/object/${bucket}/${objPath}`, {
      method: 'POST',
      headers: {
        apikey: SERVICE_KEY,
        Authorization: `Bearer ${SERVICE_KEY}`,
        'Content-Type': 'image/png',
      },
      body: Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c63000100000500010d0a2db40000000049454e44ae426082', 'hex'),
    });
    assert(up.ok, `local storage upload failed for ${bucket}/${objPath}: ${up.status}`);
  }

  // 4. Enqueue Stripe + Storage object + Storage prefix jobs (and test dedupe_key idempotency)
  const subId = `sub_mock_${runTag}`;
  const dedupeStripe = `test:${runTag}:stripe`;
  const dedupeObj = `test:${runTag}:obj`;
  const dedupePrefix = `test:${runTag}:prefix`;

  psql(`
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload) VALUES
      ('stripe_cancel_subscription', '${dedupeStripe}', '{"provider_subscription_id":"${subId}"}'),
      ('storage_delete_object', '${dedupeObj}', '{"bucket":"studio-assets","path":"${studioPath}"}'),
      ('storage_delete_prefix', '${dedupePrefix}', '{"bucket":"avatars","prefix":"${avatarPrefix}/"}')
    ON CONFLICT (dedupe_key) DO NOTHING;
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload) VALUES
      ('stripe_cancel_subscription', '${dedupeStripe}', '{"provider_subscription_id":"${subId}"}')
    ON CONFLICT (dedupe_key) DO NOTHING;
  `);

  const dedupeCount = Number(psql(`SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key = '${dedupeStripe}';`));
  assert(dedupeCount === 1, `duplicate dedupe_key should remain 1 row, got ${dedupeCount}`);

  // Run worker -> all 3 claimed and completed, 1 Stripe mock call
  r = await invokeWorker(WORKER_SECRET);
  assert(r.status === 200, `batch run expected 200, got ${r.status}`);
  body = await r.json();
  assert(body.claimed === 3 && body.failed === 0, `expected claimed=3,failed=0, got ${JSON.stringify(body)}`);
  assert(
    stripeCalls.length === 1 && stripeCalls[0].method === 'DELETE' && stripeCalls[0].url === `/v1/subscriptions/${subId}`,
    `unexpected mock stripe calls: ${JSON.stringify(stripeCalls)}`,
  );

  const completedCount = Number(
    psql(`SELECT count(*) FROM public.external_cleanup_jobs WHERE dedupe_key IN ('${dedupeStripe}','${dedupeObj}','${dedupePrefix}') AND status = 'completed';`),
  );
  assert(completedCount === 3, `expected 3 completed jobs, got ${completedCount}`);

  // Verify local Storage objects are actually removed
  for (const [bucket, objPath] of [
    ['studio-assets', studioPath],
    ['avatars', avatarPath],
  ]) {
    const chk = await fetch(`${API_URL}/storage/v1/object/${bucket}/${objPath}`, {
      headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
    });
    assert(chk.status === 400 || chk.status === 404, `expected deleted storage object ${bucket}/${objPath}, got ${chk.status}`);
  }

  // 5. Failed job recording, exponential backoff, retry_failed_cleanup_job, and 404 idempotent completion
  stripeMockMode = '500';
  const dedupeFail = `test:${runTag}:fail`;
  const failSubId = `sub_fail_${runTag}`;
  const failJobId = psql(`
    INSERT INTO public.external_cleanup_jobs (job_type, dedupe_key, payload, max_attempts)
    VALUES ('stripe_cancel_subscription', '${dedupeFail}', '{"provider_subscription_id":"${failSubId}"}', 2)
    RETURNING id;
  `);

  // Attempt 1 fails -> status='pending', attempts=1, next_run_at > now()
  r = await invokeWorker(WORKER_SECRET);
  assert(r.status === 200, `fail attempt 1 expected 200, got ${r.status}`);
  body = await r.json();
  assert(body.claimed === 1 && body.failed === 1, `fail attempt 1 expected claimed=1,failed=1, got ${JSON.stringify(body)}`);
  const state1 = psql(`SELECT status || '|' || attempts || '|' || (next_run_at > now())::text FROM public.external_cleanup_jobs WHERE id = '${failJobId}';`);
  assert(state1 === 'pending|1|true', `expected pending|1|true after attempt 1, got ${state1}`);

  // Make eligible immediately for attempt 2 -> exhausts max_attempts=2 -> status='failed'
  psql(`UPDATE public.external_cleanup_jobs SET next_run_at = now() - interval '1 second' WHERE id = '${failJobId}';`);
  r = await invokeWorker(WORKER_SECRET);
  assert(r.status === 200, `fail attempt 2 expected 200, got ${r.status}`);
  body = await r.json();
  assert(body.claimed === 1 && body.failed === 1, `fail attempt 2 expected claimed=1,failed=1, got ${JSON.stringify(body)}`);
  const state2 = psql(`SELECT status || '|' || attempts FROM public.external_cleanup_jobs WHERE id = '${failJobId}';`);
  assert(state2 === 'failed|2', `expected failed|2 after max_attempts, got ${state2}`);

  // Requeue via retry_failed_cleanup_job RPC (service_role) and succeed with Stripe 404 (idempotent)
  stripeMockMode = '404';
  const requeueRes = await fetch(`${API_URL}/rest/v1/rpc/retry_failed_cleanup_job`, {
    method: 'POST',
    headers: {
      apikey: SERVICE_KEY,
      Authorization: `Bearer ${SERVICE_KEY}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ p_job_id: failJobId }),
  });
  assert(requeueRes.ok && (await requeueRes.json()) === true, 'retry_failed_cleanup_job should return true');

  r = await invokeWorker(WORKER_SECRET);
  assert(r.status === 200, `retried job expected 200, got ${r.status}`);
  body = await r.json();
  assert(body.claimed === 1 && body.failed === 0, `retried job expected claimed=1,failed=0, got ${JSON.stringify(body)}`);
  const state3 = psql(`SELECT status FROM public.external_cleanup_jobs WHERE id = '${failJobId}';`);
  assert(state3 === 'completed', `expected completed after retry+404, got ${state3}`);

  console.log('MOCK STRIPE + LOCAL STORAGE + CLEANUP-WORKER TESTS: ALL 8 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    psql(`DELETE FROM public.external_cleanup_jobs WHERE dedupe_key LIKE 'test:${runTag}%';`);
  } catch {}
  try {
    execSync(`taskkill /PID ${serveProc.pid} /T /F`, { stdio: 'ignore' });
  } catch {}
  try {
    fs.unlinkSync(tmpEnv);
  } catch {}
  mockStripe.close();
  if (!passed) process.exitCode = 1;
}
