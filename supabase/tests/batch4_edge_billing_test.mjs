// Local mock Stripe + live create-checkout-session & stripe-webhook Edge Function test suite.
import http from 'node:http';
import crypto from 'node:crypto';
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

const WEBHOOK_SECRET = 'whsec_test_batch4_secret';
const runTag = `b4_${Date.now()}`;
const PRICE_STARTER = `price_b4_starter_${runTag}`;

let mockCheckoutMode = 'ok'; // 'ok' | 'http500' | 'no_url' | 'timeout'
let mockSubState = {
  id: `sub_b4_${runTag}`,
  customer: `cus_b4_${runTag}`,
  status: 'active',
  priceId: PRICE_STARTER,
  ownerType: 'workspace',
  ownerId: '',
  periodStart: Math.floor(Date.now() / 1000) - 3600,
  periodEnd: Math.floor(Date.now() / 1000) + 86400 * 30,
  cancelAtPeriodEnd: false,
};

const mockStripe = http.createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/v1/checkout/sessions') {
    if (mockCheckoutMode === 'timeout') {
      setTimeout(() => {
        if (!res.writableEnded) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ url: 'https://checkout.stripe.com/late' }));
        }
      }, 11500);
      return;
    }
    if (mockCheckoutMode === 'http500') {
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'mock stripe error' } }));
      return;
    }
    if (mockCheckoutMode === 'no_url') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'cs_no_url' }));
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ id: 'cs_ok', url: 'https://checkout.stripe.com/pay/cs_ok' }));
    return;
  }
  if (req.method === 'POST' && req.url === '/v1/billing_portal/sessions') {
    if (mockCheckoutMode === 'no_url') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'bps_no_url' }));
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ id: 'bps_ok', url: 'https://billing.stripe.com/session/bps_ok' }));
    return;
  }
  if (req.method === 'GET' && req.url?.startsWith('/v1/subscriptions/')) {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(
      JSON.stringify({
        id: mockSubState.id,
        customer: mockSubState.customer,
        status: mockSubState.status,
        current_period_start: mockSubState.periodStart,
        current_period_end: mockSubState.periodEnd,
        cancel_at_period_end: mockSubState.cancelAtPeriodEnd,
        metadata: { owner_type: mockSubState.ownerType, owner_id: mockSubState.ownerId },
        items: { data: [{ price: { id: mockSubState.priceId } }] },
      }),
    );
    return;
  }
  res.writeHead(404);
  res.end();
});

await new Promise((resolve) => mockStripe.listen(18925, '0.0.0.0', resolve));

const tmpEnv = path.join(os.tmpdir(), `motif-b4-env-${Date.now()}.env`);
fs.writeFileSync(
  tmpEnv,
  [
    'STRIPE_SECRET_KEY=sk_test_mock_b4',
    `STRIPE_WEBHOOK_SECRET=${WEBHOOK_SECRET}`,
    'STRIPE_API_BASE=http://host.docker.internal:18925',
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

const signPayload = (rawBody, ts = Math.floor(Date.now() / 1000), secret = WEBHOOK_SECRET) => {
  const mac = crypto.createHmac('sha256', secret).update(`${ts}.${rawBody}`).digest('hex');
  return `t=${ts},v1=${mac}`;
};

const postWebhook = (rawBody, sig) =>
  fetch(`${API_URL}/functions/v1/stripe-webhook`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(sig ? { 'stripe-signature': sig } : {}) },
    body: rawBody,
  });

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

let ownerId;
let memberId;
let wsId;
let passed = false;
try {
  ownerId = await mkUser(`b4e_own_${runTag}@test.dev`, 'B4 Edge Own');
  memberId = await mkUser(`b4e_mem_${runTag}@test.dev`, 'B4 Edge Mem');
  const ownJwt = await signIn(`b4e_own_${runTag}@test.dev`);
  const memJwt = await signIn(`b4e_mem_${runTag}@test.dev`);

  wsId = psql(`
    WITH ws AS (
      INSERT INTO public.workspaces (name, slug, type, created_by)
      VALUES ('B4 Edge Studio', 'b4-edge-${Date.now()}', 'studio', '${ownerId}')
      RETURNING id
    ),
    m2 AS (
      INSERT INTO public.workspace_members (workspace_id, user_id, role)
      SELECT id, '${memberId}', 'member' FROM ws
    )
    SELECT id FROM ws;
  `);
  //Wait: workspace_after_insert already inserts owner; map stripe_price_id on studio_starter temporarily for test
  psql(`UPDATE public.plans SET stripe_price_id = '${PRICE_STARTER}' WHERE id = 'studio_starter';`);
  mockSubState.ownerId = wsId;

  // 1. Checkout auth & validation
  let r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${memJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'studio_starter', workspace_id: wsId }),
  });
  assert(r.status === 403, `non-owner/admin checkout expected 403, got ${r.status}`);

  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'creator_pro', workspace_id: wsId }),
  });
  assert(r.status === 400, `target_type mismatch expected 400, got ${r.status}`);

  // 2. Checkout Stripe HTTP 500, missing URL, timeout, and success
  mockCheckoutMode = 'http500';
  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'studio_starter', workspace_id: wsId }),
  });
  assert(r.status === 502, `stripe 500 expected 502, got ${r.status}`);

  mockCheckoutMode = 'no_url';
  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'studio_starter', workspace_id: wsId }),
  });
  assert(r.status === 502, `missing url expected 502, got ${r.status}`);

  mockCheckoutMode = 'timeout';
  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'studio_starter', workspace_id: wsId }),
  });
  assert(r.status === 502, `stripe timeout expected 502, got ${r.status}`);

  mockCheckoutMode = 'ok';
  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'checkout', plan_id: 'studio_starter', workspace_id: wsId }),
  });
  const ckOk = await r.json();
  assert(r.status === 200 && ckOk.url === 'https://checkout.stripe.com/pay/cs_ok', `checkout ok failed: ${r.status}`);

  // 3. Webhook signature, stale timestamp, malformed JSON
  r = await postWebhook('{"id":"evt_bad"}', 't=123,v1=deadbeef');
  assert(r.status === 400, `invalid sig expected 400, got ${r.status}`);

  const staleTs = Math.floor(Date.now() / 1000) - 600;
  r = await postWebhook('{"id":"evt_stale"}', signPayload('{"id":"evt_stale"}', staleTs));
  assert(r.status === 400, `stale ts expected 400, got ${r.status}`);

  const badJson = '{not-json';
  r = await postWebhook(badJson, signPayload(badJson));
  assert(r.status === 400, `malformed json expected 400, got ${r.status}`);

  // 4. Retry after transient failure (unmapped price -> 500, then mapped -> 200)
  const tNow = Math.floor(Date.now() / 1000);
  const subPayload = (id, created, status, priceId = PRICE_STARTER, type = 'customer.subscription.updated') =>
    JSON.stringify({
      id,
      type,
      created,
      data: {
        object: {
          id: mockSubState.id,
          customer: mockSubState.customer,
          status,
          current_period_start: mockSubState.periodStart,
          current_period_end: mockSubState.periodEnd,
          cancel_at_period_end: false,
          metadata: { owner_type: 'workspace', owner_id: wsId },
          items: { data: [{ price: { id: priceId } }] },
        },
      },
    });

  const retryBody = subPayload(`evt_retry_${runTag}`, tNow - 30, 'active', 'price_unmapped', 'customer.subscription.created');
  r = await postWebhook(retryBody, signPayload(retryBody));
  assert(r.status === 500, `unmapped price expected 500, got ${r.status}`);

  // Fix price in payload/retry with same event id -> succeeds!
  const retryBodyOk = subPayload(`evt_retry_${runTag}`, tNow - 30, 'active', PRICE_STARTER, 'customer.subscription.created');
  r = await postWebhook(retryBodyOk, signPayload(retryBodyOk));
  assert(r.status === 200, `retry after failure expected 200, got ${r.status}`);
  assert(psql(`SELECT plan_id FROM public.workspaces WHERE id = '${wsId}';`) === 'studio_starter', 'workspace upgraded after retry');

  // 5. Duplicate & concurrent duplicate delivery
  r = await postWebhook(retryBodyOk, signPayload(retryBodyOk));
  assert(r.status === 200 && (await r.text()) === 'duplicate', 'duplicate event returns 200 duplicate');

  const concBody = subPayload(`evt_conc_${runTag}`, tNow - 20, 'active');
  const concSig = signPayload(concBody);
  const [c1, c2] = await Promise.all([postWebhook(concBody, concSig), postWebhook(concBody, concSig)]);
  assert([200, 409].includes(c1.status) && [200, 409].includes(c2.status), `concurrent statuses: ${c1.status}, ${c2.status}`);
  assert(c1.status === 200 || c2.status === 200, 'at least one concurrent delivery succeeded');

  // 6. Repeated past_due preserves original past_due_since
  const pdBody1 = subPayload(`evt_pd1_${runTag}`, tNow - 10, 'past_due');
  r = await postWebhook(pdBody1, signPayload(pdBody1));
  assert(r.status === 200, `pd1 expected 200, got ${r.status}`);
  const pdSince1 = psql(`SELECT past_due_since::text FROM public.subscriptions WHERE provider_subscription_id = '${mockSubState.id}';`);

  const pdBody2 = subPayload(`evt_pd2_${runTag}`, tNow - 5, 'past_due');
  r = await postWebhook(pdBody2, signPayload(pdBody2));
  assert(r.status === 200, `pd2 expected 200, got ${r.status}`);
  const pdSince2 = psql(`SELECT past_due_since::text FROM public.subscriptions WHERE provider_subscription_id = '${mockSubState.id}';`);
  assert(pdSince1 === pdSince2, `repeated past_due changed timestamp: ${pdSince1} vs ${pdSince2}`);

  // 7. Out-of-order stale event ignored
  const staleEvt = subPayload(`evt_stale_${runTag}`, tNow - 100, 'canceled');
  r = await postWebhook(staleEvt, signPayload(staleEvt));
  assert(r.status === 200 && (await r.text()) === 'ignored_stale', 'out-of-order stale event ignored');
  assert(psql(`SELECT status FROM public.subscriptions WHERE provider_subscription_id = '${mockSubState.id}';`) === 'past_due', 'status not overwritten by stale event');

  // 8. Equal-second event triggers authoritative Stripe GET /v1/subscriptions/{id} -> recovers to active
  mockSubState.status = 'active';
  const eqEvt = subPayload(`evt_eq_${runTag}`, tNow - 5, 'past_due');
  r = await postWebhook(eqEvt, signPayload(eqEvt));
  assert(r.status === 200, `equal-second event expected 200, got ${r.status}`);
  assert(psql(`SELECT status FROM public.subscriptions WHERE provider_subscription_id = '${mockSubState.id}';`) === 'active', 'equal-second authoritative fetch recovered active');
  assert(psql(`SELECT coalesce(past_due_since::text, 'NULL') FROM public.subscriptions WHERE provider_subscription_id = '${mockSubState.id}';`) === 'NULL', 'past_due_since cleared on recovery');

  // 9. Portal session works for subscribed workspace
  r = await fetch(`${API_URL}/functions/v1/create-checkout-session`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${ownJwt}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'portal', workspace_id: wsId }),
  });
  const portalOk = await r.json();
  assert(r.status === 200 && portalOk.url === 'https://billing.stripe.com/session/bps_ok', 'portal session ok');

  // 10. Subscription deleted -> canceled & free
  const delEvt = subPayload(`evt_del_${runTag}`, tNow + 1, 'canceled', PRICE_STARTER, 'customer.subscription.deleted');
  r = await postWebhook(delEvt, signPayload(delEvt));
  assert(r.status === 200, `delete evt expected 200, got ${r.status}`);
  assert(psql(`SELECT plan_id FROM public.workspaces WHERE id = '${wsId}';`) === 'free', 'downgraded to free on deletion');

  console.log('BATCH 4 EDGE BILLING (CHECKOUT + WEBHOOK) TESTS: ALL 10 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    psql(`UPDATE public.plans SET stripe_price_id = NULL WHERE id = 'studio_starter';`);
    psql(`DELETE FROM public.billing_webhook_events WHERE id LIKE '%${runTag}%';`);
    psql(`DELETE FROM public.subscriptions WHERE provider_subscription_id LIKE '%${runTag}%';`);
    if (wsId) psql(`DELETE FROM public.workspaces WHERE id = '${wsId}';`);
    if (ownerId) {
      await fetch(`${API_URL}/auth/v1/admin/users/${ownerId}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
      });
    }
    if (memberId) {
      await fetch(`${API_URL}/auth/v1/admin/users/${memberId}`, {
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
  mockStripe.close();
  if (!passed) process.exitCode = 1;
}
