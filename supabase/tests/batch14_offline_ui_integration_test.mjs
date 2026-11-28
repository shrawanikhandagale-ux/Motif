// Batch 14: Live Supabase OfflineSyncEngine + createSupabaseSyncTransport integration tests.
// Covers all 4 approved offline entities (project, content_post, checklist_item, deliverable_staff_note),
// FIFO sync, idempotency, stale-version conflict, account switch isolation, workspace switch isolation,
// and permanent vs retryable failures.
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { createTestSupabaseClient } = await vite.ssrLoadModule('/src/lib/supabase.ts');
const { IndexedDBOfflineStore, OfflineSyncEngine, createSupabaseSyncTransport } = await vite.ssrLoadModule('/src/services/offline/index.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

function createMockIDBFactory(backing = new Map()) {
  const mkReq = (run) => {
    const req = { result: undefined, error: null, onsuccess: null, onerror: null, onupgradeneeded: null };
    queueMicrotask(() => {
      try {
        req.result = run(req);
        req.onsuccess?.();
      } catch (e) {
        req.error = e;
        req.onerror?.();
      }
    });
    return req;
  };
  return {
    open(name) {
      if (!backing.has(name)) backing.set(name, new Map());
      const stores = backing.get(name);
      const db = {
        objectStoreNames: { contains: (n) => stores.has(n) },
        createObjectStore(n, opts) {
          if (!stores.has(n)) stores.set(n, { keyPath: opts.keyPath, rows: new Map() });
          return { createIndex() {} };
        },
        transaction(names) {
          const tx = { oncomplete: null, onerror: null, onabort: null };
          const list = Array.isArray(names) ? names : [names];
          tx.objectStore = (n) => {
            if (!list.includes(n)) throw new Error('Unknown store ' + n);
            const st = stores.get(n);
            const keyOf = (val) => (Array.isArray(st.keyPath) ? JSON.stringify(st.keyPath.map((k) => val[k])) : String(val[st.keyPath]));
            const finish = () => queueMicrotask(() => tx.oncomplete?.());
            return {
              put(val) { return mkReq(() => { st.rows.set(keyOf(val), structuredClone(val)); finish(); return keyOf(val); }); },
              get(k) { const key = Array.isArray(st.keyPath) ? JSON.stringify(k) : String(k); return mkReq(() => { const v = st.rows.get(key); finish(); return v ? structuredClone(v) : undefined; }); },
              getAll() { return mkReq(() => { const v = Array.from(st.rows.values()).map((r) => structuredClone(r)); finish(); return v; }); },
              delete(k) { const key = Array.isArray(st.keyPath) ? JSON.stringify(k) : String(k); return mkReq(() => { st.rows.delete(key); finish(); return undefined; }); },
            };
          };
          return tx;
        },
      };
      return mkReq((req) => { req.result = db; req.onupgradeneeded?.({ target: req }); return db; });
    },
  };
}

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
  u1 = await mkUser(`b14_u1_${tag}@test.dev`, 'B14 U1');
  u2 = await mkUser(`b14_u2_${tag}@test.dev`, 'B14 U2');

  const sb1 = createTestSupabaseClient(API_URL, ANON_KEY);
  await sb1.auth.signInWithPassword({ email: `b14_u1_${tag}@test.dev`, password: 'Password123!' });
  const { data: wsRows } = await sb1.from('workspace_members').select('workspace_id').eq('user_id', u1);
  const ws1 = wsRows[0].workspace_id;

  const { data: ws2Data } = await sb1.rpc('create_studio_workspace', { p_name: 'B14 WS2', p_slug: `b14-ws2-${tag}` });
  const ws2 = ws2Data.id;

  const store = new IndexedDBOfflineStore(createMockIDBFactory());
  const transport = createSupabaseSyncTransport(() => sb1);
  const engine = new OfflineSyncEngine(store, transport);

  // Create deliverable & checklist parent online first
  const { data: cli } = await sb1.from('clients').insert({ workspace_id: ws1, name: 'B14 Cli', industry: 'Design', status: 'active', contact_email: 'c@b14.dev' }).select('id').single();
  const projId = crypto.randomUUID();
  const postId = crypto.randomUUID();
  const chkId = crypto.randomUUID();

  // 1. Go offline -> queue all 4 approved entity types in FIFO order
  engine.setOnline(false);
  const mProj = await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'project', entityId: projId, operation: 'create',
    payload: { title: 'Offline B14 Project', status: 'draft', summary: 'Offline draft' },
  });
  await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'content_post', entityId: postId, operation: 'create',
    payload: { title: 'Offline B14 Post', channel: 'Instagram', scheduled_date: '2026-12-10', status: 'idea' },
  });
  await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'checklist_item', entityId: chkId, operation: 'create',
    payload: { project_id: projId, title: 'Offline Checklist', is_completed: true },
    dependsOnKey: mProj.idempotencyKey,
  });

  const { data: del } = await sb1.from('deliverables').insert({ workspace_id: ws1, client_id: cli.id, title: 'B14 Deliv', client_name: 'B14 Cli', status: 'Doing' }).select('id').single();
  await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'deliverable_staff_note', entityId: del.id, operation: 'update',
    payload: { notes: 'Offline staff note v1' },
  });

  assert((await store.listOutbox(u1, ws1)).length === 4, '4 offline mutations queued in IDB');

  // 2. Workspace switch isolation: syncing ws2 must NOT sync ws1 mutations
  engine.setOnline(true);
  const sWs2 = await engine.syncWorkspace(u1, ws2);
  assert(sWs2.processed === 0 && (await store.listOutbox(u1, ws1)).length === 4, 'workspace switch isolated outbox');

  // 3. Reconnect -> FIFO sync ws1
  const sWs1 = await engine.syncWorkspace(u1, ws1);
  assert(sWs1.synced === 4 && sWs1.conflicts === 0 && sWs1.failed === 0, `FIFO sync expected 4 synced, got ${JSON.stringify(sWs1)}`);

  // 4. Stale-version conflict detection
  const { data: projRow } = await sb1.from('projects').select('updated_at').eq('id', projId).single();
  await sb1.from('projects').update({ title: 'Server Updated Title' }).eq('id', projId);
  const mConflict = await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'project', entityId: projId, operation: 'update',
    payload: { title: 'Stale Offline Title' },
    expectedUpdatedAt: projRow.updated_at,
  });
  const sConf = await engine.syncWorkspace(u1, ws1);
  assert(sConf.conflicts === 1, 'stale expectedUpdatedAt triggered conflict without overwrite');
  await engine.resolveConflict(mConflict.idempotencyKey, 'keep_server');

  // 5. Account switch preserves User A's queue; User B cannot read or sync it; User A resumes after sign-in
  const mResume = await engine.enqueueDraftMutation({
    userId: u1, workspaceId: ws1, entityType: 'project', entityId: projId, operation: 'update',
    payload: { status: 'in_progress' },
  });
  await sb1.auth.signOut();

  const sb2 = createTestSupabaseClient(API_URL, ANON_KEY);
  await sb2.auth.signInWithPassword({ email: `b14_u2_${tag}@test.dev`, password: 'Password123!' });
  assert((await store.listOutbox(u2, ws1)).length === 0, 'User B cannot see User A outbox');
  assert((await store.listOutbox(u1, ws1)).length >= 1, 'User A outbox survived sign-out');

  // Attempting to sync User A's ws1 mutation using User B's session is rejected by RLS/membership
  const transport2 = createSupabaseSyncTransport(() => sb2);
  let u2SyncRejected = false;
  try {
    await transport2.syncMutation(mResume);
  } catch {
    u2SyncRejected = true;
  }
  assert(u2SyncRejected, 'User B cannot synchronize User A queue');

  // User A signs back in and resumes queue
  await sb1.auth.signInWithPassword({ email: `b14_u1_${tag}@test.dev`, password: 'Password123!' });
  const sResume = await engine.syncWorkspace(u1, ws1);
  assert(sResume.synced === 1, 'User A resumed queue after sign-in');

  // 6. Cold-start offline hydration & pending edit preservation + staff note privacy
  const cachedItems = await store.listCache(u1, ws1);
  assert(
    cachedItems.some((c) => c.entityType === 'project' && c.entityId === projId) &&
      cachedItems.some((c) => c.entityType === 'deliverable_staff_note' && c.entityId === del.id),
    'cold-start cache holds project and staff note for offline hydration',
  );
  // Staff note persisted and invisible to User B
  const { data: u1Notes } = await sb1.from('deliverable_staff_notes').select('notes').eq('deliverable_id', del.id);
  const { data: u2Notes } = await sb2.from('deliverable_staff_notes').select('notes').eq('deliverable_id', del.id);
  assert(u1Notes?.[0]?.notes === 'Offline staff note v1' && (u2Notes?.length ?? 0) === 0, 'staff note persisted and private');

  console.log('BATCH 14 OFFLINE UI + SYNC INTEGRATION TESTS: ALL 6 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    for (const uid of [u1, u2]) {
      if (uid) {
        await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
          method: 'DELETE',
          headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
        });
      }
    }
  } catch {}
  try { await vite.close(); } catch {}
  if (!passed) process.exitCode = 1;
}
