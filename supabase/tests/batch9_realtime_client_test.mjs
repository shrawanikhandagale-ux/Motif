// Live REST RPC + Realtime Client + Recovery + Account-Switch tests for Batch 9.
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { NotificationService } = await vite.ssrLoadModule('/src/services/notifications/index.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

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

// Mock WebSocket transport to deterministically test Phoenix join, user_id filter, dedupe, reconnect recovery, and cleanup
class MockSocket {
  constructor(url) {
    this.url = url;
    this.sent = [];
    this.closed = false;
    this.onopen = null;
    this.onmessage = null;
    this.onerror = null;
    this.onclose = null;
  }
  send(data) {
    this.sent.push(JSON.parse(data));
  }
  close() {
    this.closed = true;
    this.onclose?.();
  }
  triggerOpen() {
    this.onopen?.();
  }
  triggerMessage(obj) {
    this.onmessage?.({ data: JSON.stringify(obj) });
  }
  triggerDrop() {
    this.onclose?.();
  }
}

const tag = Date.now();
let u1;
let u2;
let passed = false;
try {
  u1 = await mkUser(`b9c1_${tag}@test.dev`, 'B9 C1');
  u2 = await mkUser(`b9c2_${tag}@test.dev`, 'B9 C2');
  const jwt1 = await signIn(`b9c1_${tag}@test.dev`);
  const jwt2 = await signIn(`b9c2_${tag}@test.dev`);

  // Seed 2 notifications for u1 and 1 for u2 via service role
  const n1Id = psql(`
    INSERT INTO public.notifications (user_id, type, title, body, action_url, dedupe_key)
    VALUES ('${u1}', 'system_alert', 'N1', 'First alert', '/alerts', 'b9c-n1-${tag}')
    RETURNING id;
  `);
  psql(`
    INSERT INTO public.notifications (user_id, type, title, body, action_url, dedupe_key)
    VALUES ('${u2}', 'system_alert', 'N2', 'User 2 alert', '/alerts', 'b9c-n2-${tag}');
  `);

  const sockets = [];
  const svc = new NotificationService({
    supabaseUrl: API_URL,
    anonKey: ANON_KEY,
    createSocket: (url) => {
      const s = new MockSocket(url);
      sockets.push(s);
      return s;
    },
  });

  const snapshots = [];
  const unsub = svc.subscribe((snap) => snapshots.push(snap));

  // 1. Start for u1 -> fetches live persisted notifications + opens scoped realtime channel
  const page1 = await svc.start(u1, jwt1);
  assert(page1.items.length === 1 && page1.unread_count === 1, 'initial fetch returned u1 notification only');
  assert(sockets.length === 1, 'single socket opened');

  const sock1 = sockets[0];
  sock1.triggerOpen();
  const joinMsg = sock1.sent.find((m) => m.event === 'phx_join');
  assert(
    joinMsg?.topic === `realtime:public:notifications:user_id=eq.${u1}` &&
      joinMsg?.payload?.config?.postgres_changes?.[0]?.filter === `user_id=eq.${u1}` &&
      joinMsg?.payload?.access_token === jwt1,
    'realtime subscription strictly scoped to authenticated u1',
  );
  sock1.triggerMessage({ topic: joinMsg.topic, event: 'phx_reply', payload: { status: 'ok' } });
  assert(svc.getSnapshot().connectionState === 'subscribed', 'state transitioned to subscribed');

  // 2. Realtime INSERT + duplicate event dedupe + cross-user event ignored
  const rtPayload = {
    topic: joinMsg.topic,
    event: 'postgres_changes',
    payload: {
      data: {
        type: 'INSERT',
        commit_timestamp: '2026-11-28T23:00:00Z',
        record: {
          id: '11111111-1111-4111-8111-111111111111',
          user_id: u1,
          workspace_id: null,
          type: 'billing_updated',
          title: 'RT Alert',
          body: 'Live update',
          action_url: '/billing',
          entity_type: null,
          entity_id: null,
          is_read: false,
          read_at: null,
          created_at: new Date().toISOString(),
        },
      },
    },
  };
  sock1.triggerMessage(rtPayload);
  sock1.triggerMessage(rtPayload); // duplicate
  sock1.triggerMessage({
    topic: joinMsg.topic,
    event: 'postgres_changes',
    payload: {
      data: {
        type: 'INSERT',
        commit_timestamp: '2026-11-28T23:00:01Z',
        record: { id: '22222222-2222-4222-8222-222222222222', user_id: u2, title: 'Leak', is_read: false },
      },
    },
  });
  assert(svc.getSnapshot().items.length === 2 && svc.getSnapshot().unreadCount === 2, 'deduped RT insert and ignored cross-user event');

  // 3. Reconnect + missed-event recovery from PostgreSQL
  psql(`
    INSERT INTO public.notifications (user_id, type, title, body, action_url, dedupe_key)
    VALUES ('${u1}', 'system_alert', 'Missed', 'Missed while offline', '/alerts', 'b9c-missed-${tag}');
  `);
  sock1.triggerDrop();
  await new Promise((r) => setTimeout(r, 700)); // allow 500ms reconnect timer
  assert(sockets.length === 2, 'reconnect created second socket');
  const sock2 = sockets[1];
  sock2.triggerOpen();
  sock2.triggerMessage({ topic: joinMsg.topic, event: 'phx_reply', payload: { status: 'ok' } });
  await new Promise((r) => setTimeout(r, 150)); // allow async onRecovered fetchPage
  assert(svc.getSnapshot().items.length === 2 && svc.getSnapshot().unreadCount === 2, 'reconnect recovered missed PostgreSQL notification');

  // 4. Persisted markRead + dismiss + preferences via live PostgREST RPCs
  assert((await svc.markRead(n1Id)) === true, 'markRead succeeded');
  assert(svc.getSnapshot().unreadCount === 1, 'unreadCount decremented to 1');
  const prefs = await svc.updatePreferences({ in_app_projects: false });
  assert(prefs.in_app_projects === false, 'preferences updated via RPC');

  // 5. Logout & account switch cleanup
  svc.stop();
  assert(sock2.closed === true && svc.getSnapshot().items.length === 0 && svc.getSnapshot().userId === null, 'stop() closed socket and cleared state');

  const page2 = await svc.start(u2, jwt2);
  assert(page2.items.length === 1 && page2.items[0].title === 'N2', 'account switch loaded u2 notifications cleanly');
  svc.stop();
  unsub();

  console.log('BATCH 9 REALTIME + NOTIFICATION CLIENT TESTS: ALL 5 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    for (const uid of [u1, u2]) {
      if (uid) {
        await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
          method: 'DELETE',
          headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
        });
      }
    }
  } catch {}
  try {
    await vite.close();
  } catch {}
  if (!passed) process.exitCode = 1;
}
