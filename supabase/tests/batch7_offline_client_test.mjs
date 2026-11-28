// End-to-end OfflineSyncEngine + IndexedDBOfflineStore + live Supabase sync_offline_mutation tests.
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const {
  IndexedDBOfflineStore,
  OfflineSyncEngine,
  OfflineUnsupportedError,
  SyncTransportError,
  assertOfflinePermitted,
} = await vite.ssrLoadModule('/src/services/offline/index.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

// Lightweight spec-compatible persistent IndexedDB mock backed by an external Map (simulates browser restart)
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
  const keyStr = (k) => (Array.isArray(k) ? k.join('\x00') : String(k));
  return {
    open(name) {
      if (!backing.has(name)) backing.set(name, new Map());
      const stores = backing.get(name);
      const db = {
        objectStoreNames: { contains: (s) => stores.has(s) },
        createObjectStore(s, opts) {
          if (!stores.has(s)) stores.set(s, { keyPath: opts.keyPath, rows: new Map() });
          return { createIndex: () => {} };
        },
        transaction(names) {
          const tx = { oncomplete: null, onerror: null, onabort: null };
          const list = Array.isArray(names) ? names : [names];
          let pending = 0;
          const finish = () => {
            if (--pending === 0) queueMicrotask(() => tx.oncomplete?.());
          };
          tx.objectStore = (s) => {
            const st = stores.get(s);
            return {
              put(val) {
                pending++;
                const kp = Array.isArray(st.keyPath) ? st.keyPath.map((k) => val[k]) : val[st.keyPath];
                st.rows.set(keyStr(kp), structuredClone(val));
                finish();
              },
              get(k) {
                return mkReq(() => {
                  const v = st.rows.get(keyStr(k));
                  return v ? structuredClone(v) : undefined;
                });
              },
              getAll() {
                return mkReq(() => Array.from(st.rows.values()).map((v) => structuredClone(v)));
              },
              delete(k) {
                pending++;
                st.rows.delete(keyStr(k));
                finish();
              },
            };
          };
          queueMicrotask(() => {
            if (pending === 0) tx.oncomplete?.();
          });
          return tx;
        },
      };
      const req = { result: db, error: null, onsuccess: null, onerror: null, onupgradeneeded: null };
      queueMicrotask(() => {
        req.onupgradeneeded?.();
        req.onsuccess?.();
      });
      return req;
    },
  };
}

const mkSupabaseTransport = (jwt, state = { failNextNetwork: false }) => ({
  async syncMutation(m) {
    if (state.failNextNetwork) {
      state.failNextNetwork = false;
      throw new SyncTransportError('Simulated network interruption', true, 503);
    }
    const res = await fetch(`${API_URL}/rest/v1/rpc/sync_offline_mutation`, {
      method: 'POST',
      headers: {
        apikey: ANON_KEY,
        Authorization: `Bearer ${jwt}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        p_workspace_id: m.workspaceId,
        p_idempotency_key: m.idempotencyKey,
        p_entity_type: m.entityType,
        p_operation: m.operation,
        p_entity_id: m.entityId,
        p_payload: m.payload,
        p_expected_updated_at: m.expectedUpdatedAt,
        p_force_overwrite: !!m.forceOverwrite,
      }),
    });
    const data = await res.json();
    if (!res.ok) {
      const transient = res.status >= 500 || res.status === 429;
      throw new SyncTransportError(data?.message ?? `HTTP ${res.status}`, transient, res.status);
    }
    return data;
  },
});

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

const psql = (sql) =>
  execSync('docker exec -i supabase_db_motif psql -U postgres -d postgres -v ON_ERROR_STOP=1 -qtA', { input: sql }).toString().trim();

const tag = Date.now();
let u1;
let u2;
let ws1;
let passed = false;
try {
  u1 = await mkUser(`b7e1_${tag}@test.dev`, 'B7 E1');
  u2 = await mkUser(`b7e2_${tag}@test.dev`, 'B7 E2');
  const jwt1 = await signIn(`b7e1_${tag}@test.dev`);
  ws1 = psql(`SELECT id FROM public.workspaces WHERE created_by = '${u1}' AND type = 'personal';`);

  const backing = new Map();
  const idb1 = createMockIDBFactory(backing);
  const store1 = new IndexedDBOfflineStore(idb1);
  const netState = { failNextNetwork: false };
  const engine1 = new OfflineSyncEngine(store1, mkSupabaseTransport(jwt1, netState));

  // 1. Online-only operations rejected immediately without queueing
  for (const act of ['binary_upload', 'billing', 'invitation', 'reviewer_action', 'client_create', 'auto_publish']) {
    let threw = false;
    try {
      assertOfflinePermitted(act);
    } catch (e) {
      threw = e instanceof OfflineUnsupportedError;
    }
    assert(threw, `${act} should throw OfflineUnsupportedError`);
  }

  // 2. Offline draft creation + dependency ordering (checklist item depends on project)
  engine1.setOnline(false);
  const projId = crypto.randomUUID();
  const chkId = crypto.randomUUID();
  const mProj = await engine1.enqueueDraftMutation({
    userId: u1,
    workspaceId: ws1,
    entityType: 'project',
    entityId: projId,
    operation: 'create',
    payload: { title: 'Offline Campaign', status: 'draft' },
  });
  const mChk = await engine1.enqueueDraftMutation({
    userId: u1,
    workspaceId: ws1,
    entityType: 'checklist_item',
    entityId: chkId,
    operation: 'create',
    payload: { project_id: projId, title: 'Deliver SVG', is_completed: false },
    dependsOnKey: mProj.idempotencyKey,
  });

  // 3. Simulated browser refresh / restart (new store + engine over same IDB backing)
  const store2 = new IndexedDBOfflineStore(createMockIDBFactory(backing));
  const engine2 = new OfflineSyncEngine(store2, mkSupabaseTransport(jwt1, netState));
  const persisted = await store2.listOutbox(u1, ws1);
  assert(persisted.length === 2, `expected 2 persisted mutations after restart, got ${persisted.length}`);

  // 4. Network interruption during sync -> exponential backoff, checklist deferred (not corrupted!)
  engine2.setOnline(true);
  netState.failNextNetwork = true;
  const rNet = await engine2.syncWorkspace(u1, ws1, 1_000_000);
  assert(rNet.deferred === 2 && rNet.conflicts === 0, `expected 2 deferred on network error, got ${JSON.stringify(rNet)}`);
  const projAfterNet = await store2.getOutbox(mProj.idempotencyKey);
  assert(projAfterNet.status === 'pending' && projAfterNet.attempts === 1 && projAfterNet.nextRetryAt === 1_001_000, 'backoff recorded');

  // 5. Reconnect after backoff -> both project and dependent checklist item sync in order
  const rOk = await engine2.syncWorkspace(u1, ws1, 1_002_000);
  assert(rOk.synced === 2 && rOk.failed === 0, `expected 2 synced, got ${JSON.stringify(rOk)}`);

  // 6. Conflict detection & resolution (keep_local)
  const syncedProj = await store2.getCache(u1, ws1, 'project', projId);
  psql(`UPDATE public.projects SET title = 'Remote Edit', updated_at = now() + interval '10 seconds' WHERE id = '${projId}';`);
  const mUpd = await engine2.enqueueDraftMutation({
    userId: u1,
    workspaceId: ws1,
    entityType: 'project',
    entityId: projId,
    operation: 'update',
    payload: { title: 'Local Edit' },
    expectedUpdatedAt: syncedProj.serverUpdatedAt,
  });
  const rConf = await engine2.syncWorkspace(u1, ws1);
  assert(rConf.conflicts === 1, `expected 1 conflict, got ${JSON.stringify(rConf)}`);
  const confItem = await store2.getOutbox(mUpd.idempotencyKey);
  assert(confItem.conflict?.serverRecord?.title === 'Remote Edit' && confItem.conflict?.localPayload?.title === 'Local Edit', 'both conflict versions preserved');

  await engine2.resolveConflict(mUpd.idempotencyKey, 'keep_local');
  const rRes = await engine2.syncWorkspace(u1, ws1);
  assert(rRes.synced === 1, `expected 1 synced after keep_local, got ${JSON.stringify(rRes)}`);
  assert(psql(`SELECT title FROM public.projects WHERE id = '${projId}';`) === 'Local Edit', 'server updated after conflict resolution');

  // 7. Account switch / logout isolation: u2 session purges u1's cached data & outbox
  await engine2.onSessionChange(u2);
  assert((await store2.listCache(u1, ws1)).length === 0, 'u1 cache purged on u2 login');
  assert((await store2.listOutbox(u1, ws1)).length === 0, 'u1 outbox purged on u2 login');

  console.log('BATCH 7 OFFLINE STORE + SYNC ENGINE + LIVE RPC TESTS: ALL 7 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    for (const uid of [u1, u2].filter(Boolean)) {
      await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
        method: 'DELETE',
        headers: { apikey: SERVICE_KEY, Authorization: 'Bearer ' + SERVICE_KEY },
      });
    }
  } catch {}
  await vite.close();
  if (!passed) process.exitCode = 1;
}
