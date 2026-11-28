import type { OfflineCacheEntry, OfflineEntityType, OutboxMutation } from './types';

const DB_NAME = 'motif_offline_v1';
const DB_VERSION = 1;
const CACHE_STORE = 'cache';
const OUTBOX_STORE = 'outbox';

function reqToPromise<T>(req: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error ?? new Error('IndexedDB request failed'));
  });
}

function txDone(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error ?? new Error('IndexedDB transaction failed'));
    tx.onabort = () => reject(tx.error ?? new Error('IndexedDB transaction aborted'));
  });
}

export interface OfflineStore {
  putCache<T>(entry: OfflineCacheEntry<T>): Promise<void>;
  getCache<T>(userId: string, workspaceId: string, entityType: OfflineEntityType, entityId: string): Promise<OfflineCacheEntry<T> | null>;
  listCache(userId: string, workspaceId: string, entityType?: OfflineEntityType): Promise<OfflineCacheEntry[]>;
  putOutbox(mutation: OutboxMutation): Promise<void>;
  getOutbox(idempotencyKey: string): Promise<OutboxMutation | null>;
  listOutbox(userId: string, workspaceId: string): Promise<OutboxMutation[]>;
  nextSeq(): Promise<number>;
  clearUser(userId: string): Promise<void>;
  clearOtherUsers(activeUserId: string): Promise<void>;
  clearWorkspace(userId: string, workspaceId: string): Promise<void>;
}

export class IndexedDBOfflineStore implements OfflineStore {
  private readonly factory: IDBFactory;
  private dbPromise: Promise<IDBDatabase> | null = null;
  private seqCounter = 0;

  constructor(factory?: IDBFactory) {
    const f = factory ?? (typeof globalThis !== 'undefined' ? (globalThis as { indexedDB?: IDBFactory }).indexedDB : undefined);
    if (!f) throw new Error('IndexedDB is not available in this environment');
    this.factory = f;
  }

  private open(): Promise<IDBDatabase> {
    if (this.dbPromise) return this.dbPromise;
    this.dbPromise = new Promise((resolve, reject) => {
      const req = this.factory.open(DB_NAME, DB_VERSION);
      req.onupgradeneeded = () => {
        const db = req.result;
        if (!db.objectStoreNames.contains(CACHE_STORE)) {
          db.createObjectStore(CACHE_STORE, { keyPath: ['userId', 'workspaceId', 'entityType', 'entityId'] });
        }
        if (!db.objectStoreNames.contains(OUTBOX_STORE)) {
          const outbox = db.createObjectStore(OUTBOX_STORE, { keyPath: 'idempotencyKey' });
          outbox.createIndex('by_user_ws', ['userId', 'workspaceId'], { unique: false });
        }
      };
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error ?? new Error('Failed to open IndexedDB'));
    });
    return this.dbPromise;
  }

  async nextSeq(): Promise<number> {
    const db = await this.open();
    const tx = db.transaction(OUTBOX_STORE, 'readonly');
    const all = await reqToPromise(tx.objectStore(OUTBOX_STORE).getAll() as IDBRequest<OutboxMutation[]>);
    const maxSeq = all.reduce((m, r) => Math.max(m, r.seq), this.seqCounter);
    this.seqCounter = maxSeq + 1;
    return this.seqCounter;
  }

  async putCache<T>(entry: OfflineCacheEntry<T>): Promise<void> {
    const db = await this.open();
    const tx = db.transaction(CACHE_STORE, 'readwrite');
    tx.objectStore(CACHE_STORE).put(entry);
    await txDone(tx);
  }

  async getCache<T>(
    userId: string,
    workspaceId: string,
    entityType: OfflineEntityType,
    entityId: string,
  ): Promise<OfflineCacheEntry<T> | null> {
    const db = await this.open();
    const tx = db.transaction(CACHE_STORE, 'readonly');
    const res = await reqToPromise(
      tx.objectStore(CACHE_STORE).get([userId, workspaceId, entityType, entityId]) as IDBRequest<OfflineCacheEntry<T> | undefined>,
    );
    return res ?? null;
  }

  async listCache(userId: string, workspaceId: string, entityType?: OfflineEntityType): Promise<OfflineCacheEntry[]> {
    const db = await this.open();
    const tx = db.transaction(CACHE_STORE, 'readonly');
    const all = await reqToPromise(tx.objectStore(CACHE_STORE).getAll() as IDBRequest<OfflineCacheEntry[]>);
    return all.filter(
      (r) => r.userId === userId && r.workspaceId === workspaceId && (!entityType || r.entityType === entityType),
    );
  }

  async putOutbox(mutation: OutboxMutation): Promise<void> {
    const db = await this.open();
    const tx = db.transaction(OUTBOX_STORE, 'readwrite');
    tx.objectStore(OUTBOX_STORE).put(mutation);
    await txDone(tx);
  }

  async getOutbox(idempotencyKey: string): Promise<OutboxMutation | null> {
    const db = await this.open();
    const tx = db.transaction(OUTBOX_STORE, 'readonly');
    const res = await reqToPromise(tx.objectStore(OUTBOX_STORE).get(idempotencyKey) as IDBRequest<OutboxMutation | undefined>);
    return res ?? null;
  }

  async listOutbox(userId: string, workspaceId: string): Promise<OutboxMutation[]> {
    const db = await this.open();
    const tx = db.transaction(OUTBOX_STORE, 'readonly');
    const all = await reqToPromise(tx.objectStore(OUTBOX_STORE).getAll() as IDBRequest<OutboxMutation[]>);
    return all.filter((m) => m.userId === userId && m.workspaceId === workspaceId).sort((a, b) => a.seq - b.seq);
  }

  async clearUser(userId: string): Promise<void> {
    const db = await this.open();
    const tx = db.transaction([CACHE_STORE, OUTBOX_STORE], 'readwrite');
    const cAll = await reqToPromise(tx.objectStore(CACHE_STORE).getAll() as IDBRequest<OfflineCacheEntry[]>);
    for (const c of cAll) {
      if (c.userId === userId) tx.objectStore(CACHE_STORE).delete([c.userId, c.workspaceId, c.entityType, c.entityId]);
    }
    const oAll = await reqToPromise(tx.objectStore(OUTBOX_STORE).getAll() as IDBRequest<OutboxMutation[]>);
    for (const o of oAll) {
      if (o.userId === userId) tx.objectStore(OUTBOX_STORE).delete(o.idempotencyKey);
    }
    await txDone(tx);
  }

  async clearOtherUsers(activeUserId: string): Promise<void> {
    const db = await this.open();
    const tx = db.transaction([CACHE_STORE, OUTBOX_STORE], 'readwrite');
    const cAll = await reqToPromise(tx.objectStore(CACHE_STORE).getAll() as IDBRequest<OfflineCacheEntry[]>);
    for (const c of cAll) {
      if (c.userId !== activeUserId) tx.objectStore(CACHE_STORE).delete([c.userId, c.workspaceId, c.entityType, c.entityId]);
    }
    const oAll = await reqToPromise(tx.objectStore(OUTBOX_STORE).getAll() as IDBRequest<OutboxMutation[]>);
    for (const o of oAll) {
      if (o.userId !== activeUserId) tx.objectStore(OUTBOX_STORE).delete(o.idempotencyKey);
    }
    await txDone(tx);
  }

  async clearWorkspace(userId: string, workspaceId: string): Promise<void> {
    const db = await this.open();
    const tx = db.transaction([CACHE_STORE, OUTBOX_STORE], 'readwrite');
    const cAll = await reqToPromise(tx.objectStore(CACHE_STORE).getAll() as IDBRequest<OfflineCacheEntry[]>);
    for (const c of cAll) {
      if (c.userId === userId && c.workspaceId === workspaceId) {
        tx.objectStore(CACHE_STORE).delete([c.userId, c.workspaceId, c.entityType, c.entityId]);
      }
    }
    const oAll = await reqToPromise(tx.objectStore(OUTBOX_STORE).getAll() as IDBRequest<OutboxMutation[]>);
    for (const o of oAll) {
      if (o.userId === userId && o.workspaceId === workspaceId) tx.objectStore(OUTBOX_STORE).delete(o.idempotencyKey);
    }
    await txDone(tx);
  }
}
