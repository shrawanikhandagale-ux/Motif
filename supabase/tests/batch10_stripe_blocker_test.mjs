// Batch 10: Targeted tests for Stripe webhook missing STRIPE_SECRET_KEY blocker,
// 404 non-retryable missing subscription, and retry recovery after config is restored.
import http from 'node:http';
import crypto from 'node:crypto';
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

const WEBHOOK_SECRET = 'whsec_test_batch10_secret';
const runTag = `b10_${Date.now()}`;
const PRICE_STARTER = `price_b10_${runTag}`;
const SUB_ID = `sub_b10_${runTag}`;
const CUS_ID = `cus_b10_${runTag}`;

const psql = (sql) =>
  execSync('docker exec -i supabase_db_motif psql -U postgres -d postgres -v ON_ERROR_STOP=1 -qtA', { input: sql }).toString().trim();

const signWebhook = (payload) => {
  const t = Math.floor(Date.now() / 1000);
  const sig = crypto.createHmac('sha256', WEBHOOK_SECRET).update(`${t}.${payload}`).digest('hex');
  return `t=${t},v1=${sig}`;
};

const startServe = async (envLines) => {
  const envFile = path.join(os.tmpdir(), `motif-b10-env-${Date.now()}-${Math.random().toString(36).slice(2)}.env`);
  fs.writeFileSync(envFile, envLines.join('\n'), 'utf8');
  const proc = spawn('npx', ['--yes', 'supabase@latest', 'functions', 'serve', '--env-file', envFile], {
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
    proc.stdout.on('data', onData);
    proc.stderr.on('data', onData);
  });
  return {
    stop: () => {
      try { execSync(`taskkill /PID ${proc.pid} /T /F`, { stdio: 'ignore' }); } catch {}
      try { fs.unlinkSync(envFile); } catch {}
    },
  };
};

let ownerId;
let wsId;
let mockStripe;
let serverHandle;
let passed = false;

try {
  // Create test user + studio workspace + mapped plan
  const uRes = await fetch(API_URL + '/auth/v1/admin/users', {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: `b10_${runTag}@test.dev`, password: 'Password123!', email_confirm: true, user_metadata: { full_name: 'B10' } }),
  });
  ownerId = (await uRes.json()).id;

  wsId = psql(`
    INSERT INTO public.workspaces (name, slug, type, created_by)
    VALUES ('B10 Studio', 'b10-studio-${Date.now()}', 'studio', '${ownerId}')
    RETURNING id;
  `);
  psql(`UPDATE public.plans SET stripe_price_id = '${PRICE_STARTER}' WHERE id = 'studio_starter';`);

  // Phase 1: Serve WITHOUT STRIPE_SECRET_KEY
  serverHandle = await startServe([
    `STRIPE_WEBHOOK_SECRET=${WEBHOOK_SECRET}`,
    'ALLOWED_ORIGIN=http://localhost:5173',
  ]);

  const sendEv = async (ev) => {
    const body = JSON.stringify(ev);
    return fetch(`${API_URL}/functions/v1/stripe-webhook`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'stripe-signature': signWebhook(body) },
      body,
    });
  };

  const evInvFail = {
    id: `evt_b10_inv_fail_${runTag}`,
    type: 'invoice.payment_failed',
    created: Math.floor(Date.now() / 1000),
    data: { object: { id: 'in_1', subscription: SUB_ID } },
  };
  const evInvPaid = {
    id: `evt_b10_inv_paid_${runTag}`,
    type: 'invoice.paid',
    created: Math.floor(Date.now() / 1000),
    data: { object: { id: 'in_2', subscription: SUB_ID } },
  };
  const evCheckoutSub = {
    id: `evt_b10_chk_sub_${runTag}`,
    type: 'checkout.session.completed',
    created: Math.floor(Date.now() / 1000),
    data: { object: { id: 'cs_1', mode: 'subscription', subscription: SUB_ID } },
  };

  for (const ev of [evInvFail, evInvPaid, evCheckoutSub]) {
    const r = await sendEv(ev);
    const txt = await r.text();
    assert(r.status === 500 && !txt.includes('sk_'), `${ev.type} without STRIPE_SECRET_KEY expected 500, got ${r.status}`);
    const st = psql(`SELECT status FROM public.billing_webhook_events WHERE id = '${ev.id}';`);
    assert(st === 'failed', `${ev.type} event status expected 'failed', got '${st}'`);
  }

  // Non-subscription checkout & non-subscription invoice are legitimately ignored (200)
  const rOneTime = await sendEv({
    id: `evt_b10_onetime_${runTag}`,
    type: 'checkout.session.completed',
    created: Math.floor(Date.now() / 1000),
    data: { object: { id: 'cs_2', mode: 'payment' } },
  });
  assert(rOneTime.status === 200 && (await rOneTime.text()) === 'ignored', 'one-time checkout ignored cleanly');

  serverHandle.stop();
  serverHandle = null;

  // Phase 2: Start mock Stripe + serve WITH STRIPE_SECRET_KEY -> replay failed event + test 404 non-retry
  mockStripe = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === `/v1/subscriptions/${SUB_ID}`) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        id: SUB_ID,
        customer: CUS_ID,
        status: 'past_due',
        current_period_start: Math.floor(Date.now() / 1000) - 3600,
        current_period_end: Math.floor(Date.now() / 1000) + 86400 * 30,
        cancel_at_period_end: false,
        metadata: { owner_type: 'workspace', owner_id: wsId },
        items: { data: [{ price: { id: PRICE_STARTER } }] },
      }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise((resolve) => mockStripe.listen(18926, '0.0.0.0', resolve));

  serverHandle = await startServe([
    'STRIPE_SECRET_KEY=sk_test_mock_b10',
    `STRIPE_WEBHOOK_SECRET=${WEBHOOK_SECRET}`,
    'STRIPE_API_BASE=http://host.docker.internal:18926',
    'ALLOWED_ORIGIN=http://localhost:5173',
  ]);

  // Replay exact same evt_b10_inv_fail -> should re-claim 'failed', succeed (200), and apply past_due state
  const rRetry = await sendEv(evInvFail);
  assert(rRetry.status === 200, `retry after config fix expected 200, got ${rRetry.status}`);
  const subStatus = psql(`SELECT status FROM public.subscriptions WHERE provider_subscription_id = '${SUB_ID}';`);
  assert(subStatus === 'past_due', `subscription expected past_due after retry, got ${subStatus}`);

  // Second replay -> idempotent duplicate (200 duplicate)
  const rDup = await sendEv(evInvFail);
  assert(rDup.status === 200 && (await rDup.text()) === 'duplicate', 'second replay returns duplicate');

  // Permanently missing subscription (Stripe 404) -> ignored (200), no infinite retries
  const r404 = await sendEv({
    id: `evt_b10_404_${runTag}`,
    type: 'invoice.paid',
    created: Math.floor(Date.now() / 1000),
    data: { object: { id: 'in_404', subscription: 'sub_nonexistent_404' } },
  });
  assert(r404.status === 200 && (await r404.text()) === 'ignored', 'Stripe 404 subscription returns 200 ignored');

  console.log('BATCH 10 STRIPE BLOCKER & RETRY TESTS: ALL 5 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try { serverHandle?.stop(); } catch {}
  try { mockStripe?.close(); } catch {}
  try {
    psql(`DELETE FROM public.billing_webhook_events WHERE id LIKE 'evt_b10_%${runTag}';`);
    if (wsId) psql(`DELETE FROM public.workspaces WHERE id = '${wsId}';`);
    if (ownerId) {
      await fetch(`${API_URL}/auth/v1/admin/users/${ownerId}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
      });
    }
  } catch {}
  if (!passed) process.exitCode = 1;
}
