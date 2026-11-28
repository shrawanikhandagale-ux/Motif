// Local mock Turnstile + live submit-inquiry Edge Function test suite.
// Spawns `supabase functions serve --env-file <tmpEnv>` + local mock Turnstile HTTP server on port 18923.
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

const mockServer = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const params = new URLSearchParams(body);
    const token = params.get('response') || '';
    if (token === 'slow') {
      setTimeout(() => {
        if (!res.writableEnded) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ success: true, hostname: 'localhost' }));
        }
      }, 6000);
      return;
    }
    if (token === 'malformed') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end('<<<not-json>>>');
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    if (token.startsWith('valid-')) {
      res.end(JSON.stringify({ success: true, hostname: 'localhost' }));
    } else if (token === 'wrong-host') {
      res.end(JSON.stringify({ success: true, hostname: 'evil.com' }));
    } else if (token === 'expired') {
      res.end(JSON.stringify({ success: false, 'error-codes': ['timeout-or-duplicate'] }));
    } else {
      res.end(JSON.stringify({ success: false, 'error-codes': ['invalid-input-response'] }));
    }
  });
});

await new Promise((r) => mockServer.listen(18923, '0.0.0.0', r));

const tmpEnv = path.join(os.tmpdir(), 'motif_b11_mock_' + Date.now() + '.env');
fs.writeFileSync(
  tmpEnv,
  [
    'TURNSTILE_SECRET_KEY=mock-secret',
    'TURNSTILE_EXPECTED_HOSTNAME=localhost',
    'TURNSTILE_VERIFY_URL=http://host.docker.internal:18923/siteverify',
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

let sellerId;
let buyerId;
let passed = false;
try {
  const mkUser = async (email, name) => {
    const r = await fetch(API_URL + '/auth/v1/admin/users', {
      method: 'POST',
      headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY, 'Content-Type': 'application/json' },
      body: JSON.stringify({ email, password: 'Password1234', email_confirm: true, user_metadata: { full_name: name } }),
    });
    return r.json();
  };
  const seller = await mkUser('b11-seller-' + Date.now() + '@test.dev', 'Seller');
  const buyer = await mkUser('b11-buyer-' + Date.now() + '@test.dev', 'Buyer');
  sellerId = seller.id;
  buyerId = buyer.id;

  const wsRes = await fetch(API_URL + '/rest/v1/workspaces?created_by=eq.' + sellerId + '&type=eq.personal&select=id', {
    headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
  });
  const wsId = (await wsRes.json())[0].id;

  const insList = async (slug, pub) => {
    const r = await fetch(API_URL + '/rest/v1/marketplace_listings?select=id', {
      method: 'POST',
      headers: {
        apikey: SERVICE_KEY,
        Authorization: 'Bearer ' + SERVICE_KEY,
        'Content-Type': 'application/json',
        Prefer: 'return=representation',
      },
      body: JSON.stringify({
        workspace_id: wsId,
        seller_id: sellerId,
        title: slug,
        slug,
        tagline: 't',
        description: 'd',
        category: 'type',
        price_cents: 1000,
        is_published: pub,
      }),
    });
    return (await r.json())[0].id;
  };
  const pubId = await insList('pub-' + Date.now(), true);
  const unpubId = await insList('unpub-' + Date.now(), false);

  const tokRes = await fetch(API_URL + '/auth/v1/token?grant_type=password', {
    method: 'POST',
    headers: { apikey: ANON_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: buyer.email, password: 'Password1234' }),
  });
  const buyerJwt = (await tokRes.json()).access_token;

  const callFn = (payload, jwt) =>
    fetch(API_URL + '/functions/v1/submit-inquiry', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        apikey: ANON_KEY,
        ...(jwt ? { Authorization: 'Bearer ' + jwt } : {}),
      },
      body: JSON.stringify(payload),
    });

  const runId = Date.now();
  const tokReuse404 = 'valid-reuse-after-404-' + runId;

  // 1. Unpublished & nonexistent listing -> 404 (must NOT consume token)
  const t1 = await callFn({ listing_id: unpubId, buyer_email: 'a@b.com', subject: 'S', message: 'M', turnstile_token: tokReuse404 });
  assert(t1.status === 404, 'unpublished listing -> 404, got ' + t1.status);
  const t2 = await callFn({ listing_id: '00000000-0000-0000-0000-000000000099', buyer_email: 'a@b.com', subject: 'S', message: 'M', turnstile_token: tokReuse404 });
  assert(t2.status === 404, 'nonexistent listing -> 404, got ' + t2.status);

  // 2. Invalid, expired, wrong-hostname, malformed, slow(5s timeout) -> 403
  for (const tok of ['invalid', 'expired', 'wrong-host', 'malformed', 'slow']) {
    const r = await callFn({ listing_id: pubId, buyer_email: 'a@b.com', subject: 'S', message: 'M', turnstile_token: tok });
    assert(r.status === 403, tok + ' token -> 403, got ' + r.status);
  }

  // 3. Valid anonymous inquiry (reusing token from 404 proves 404 did not consume it) -> 201
  const t3 = await callFn({ listing_id: pubId, buyer_email: 'anon1@b.com', subject: 'Anon Q', message: 'Hello', turnstile_token: tokReuse404 });
  const t3Json = await t3.json();
  assert(t3.status === 201 && t3Json.ok === true, 'valid anon inquiry -> 201, got ' + t3.status);

  // 4. Reused token -> 403
  const t4 = await callFn({ listing_id: pubId, buyer_email: 'anon2@b.com', subject: 'Anon Q2', message: 'Hello', turnstile_token: tokReuse404 });
  assert(t4.status === 403, 'reused token -> 403, got ' + t4.status);

  // 5. Valid authenticated inquiry -> 201 with verified buyer_user_id (ignoring spoofed buyer_user_id)
  const t5 = await callFn({ listing_id: pubId, buyer_email: 'rot1@b.com', buyer_user_id: sellerId, subject: 'Auth Q', message: 'Hi', turnstile_token: 'valid-auth-' + runId + '-1' }, buyerJwt);
  const t5Json = await t5.json();
  assert(t5.status === 201, 'valid auth inquiry -> 201, got ' + t5.status);
  const checkRow = await (
    await fetch(API_URL + '/rest/v1/marketplace_inquiries?id=eq.' + t5Json.id + '&select=buyer_user_id', {
      headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
    })
  ).json();
  assert(checkRow[0].buyer_user_id === buyerId, 'buyer_user_id derived from JWT, not spoofed');

  // 6. Authenticated email-rotation rate limit (4 more pass, 6th -> 429)
  for (let i = 2; i <= 5; i++) {
    const r = await callFn({ listing_id: pubId, buyer_email: 'rot' + i + '@b.com', subject: 'S', message: 'M', turnstile_token: 'valid-auth-' + runId + '-' + i }, buyerJwt);
    assert(r.status === 201, 'auth inquiry ' + i + ' -> 201, got ' + r.status);
  }
  const t6 = await callFn({ listing_id: pubId, buyer_email: 'rot6@b.com', subject: 'S', message: 'M', turnstile_token: 'valid-auth-' + runId + '-6' }, buyerJwt);
  assert(t6.status === 429, '6th auth inquiry w/ rotated email -> 429, got ' + t6.status);

  console.log('MOCK TURNSTILE + LIVE SUBMIT-INQUIRY TESTS: ALL 13 PASSED');
  passed = true;
} catch (err) {
  console.error(err);
} finally {
  try {
    if (process.platform === 'win32' && serveProc.pid) {
      execSync('taskkill /pid ' + serveProc.pid + ' /T /F', { stdio: 'ignore' });
    } else {
      serveProc.kill();
    }
  } catch {}
  try { fs.unlinkSync(tmpEnv); } catch {}
  mockServer.closeAllConnections?.();
  mockServer.close();
  if (buyerId) await fetch(API_URL + '/auth/v1/admin/users/' + buyerId, { method: 'DELETE', headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY } });
  if (sellerId) await fetch(API_URL + '/auth/v1/admin/users/' + sellerId, { method: 'DELETE', headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY } });
  process.exit(passed ? 0 : 1);
}
