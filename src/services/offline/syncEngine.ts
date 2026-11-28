import type { OfflineStore } from './idbStore';
import {
  OfflineUnsupportedError,
  SyncTransportError,
  type OfflineEntityType,
  type OnlineOnlyAction,
  type OutboxMutation,
  type SyncTransport,
} from './types';

const ONLINE_ONLY_ACTIONS = new Set<OnlineOnlyAction>([
  'binary_upload',
  'auth_change',
  'billing',
  'auto_publish',
  'invitation',
  'client_create',
  'membership_change',
  'reviewer_action',
  'role_change',
]);

export function assertOfflinePermitted(action: OnlineOnlyAction): never {
  if (ONLINE_ONLY_ACTIONS.has(action)) {
    throw new OfflineUnsupportedError(action);
  }
  throw new OfflineUnsupportedError(action);
}

export interface EnqueueMutationInput {
  idempotencyKey?: string;
  userId: string;
  workspaceId: string;
  entityType: OfflineEntityType;
  entityId: string;
  operation: 'create' | 'update';
  payload: Record<string, unknown>;
  expectedUpdatedAt?: string | null;
  dependsOnKey?: string | null;
}

export interface SyncRunSummary {
  processed: number;
  synced: number;
  conflicts: number;
  deferred: number;
  failed: number;
}

export class OfflineSyncEngine {
  private readonly store: OfflineStore;
  private readonly transport: SyncTransport;
  private syncing = false;
  private online = true;

  constructor(store: OfflineStore, transport: SyncTransport) {
    this.store = store;
    this.transport = transport;
  }

  setOnline(isOnline: boolean): void {
    this.online = isOnline;
  }

  async enqueueDraftMutation(input: EnqueueMutationInput): Promise<OutboxMutation> {
    const idempotencyKey = input.idempotencyKey ?? crypto.randomUUID();
    const existing = await this.store.getOutbox(idempotencyKey);
    if (existing) return existing;

    const nowIso = new Date().toISOString();
    const seq = await this.store.nextSeq();
    const mutation: OutboxMutation = {
      idempotencyKey,
      seq,
      userId: input.userId,
      workspaceId: input.workspaceId,
      entityType: input.entityType,
      entityId: input.entityId,
      operation: input.operation,
      payload: input.payload,
      expectedUpdatedAt: input.expectedUpdatedAt ?? null,
      dependsOnKey: input.dependsOnKey ?? null,
      status: 'pending',
      attempts: 0,
      maxAttempts: 5,
      nextRetryAt: 0,
      lastError: null,
      conflict: null,
      createdAt: nowIso,
    };

    const prevCache = await this.store.getCache(input.userId, input.workspaceId, input.entityType, input.entityId);
    await this.store.putCache({
      userId: input.userId,
      workspaceId: input.workspaceId,
      entityType: input.entityType,
      entityId: input.entityId,
      data: { ...(prevCache?.data ?? {}), ...input.payload, id: input.entityId },
      serverUpdatedAt: input.expectedUpdatedAt ?? prevCache?.serverUpdatedAt ?? null,
      localUpdatedAt: nowIso,
      syncState: 'pending',
    });
    await this.store.putOutbox(mutation);
    return mutation;
  }

  async resolveConflict(idempotencyKey: string, choice: 'keep_local' | 'keep_server'): Promise<OutboxMutation> {
    const mut = await this.store.getOutbox(idempotencyKey);
    if (!mut || mut.status !== 'conflict' || !mut.conflict) {
      throw new Error('Conflict record not found');
    }

    if (choice === 'keep_server') {
      await this.store.putCache({
        userId: mut.userId,
        workspaceId: mut.workspaceId,
        entityType: mut.entityType,
        entityId: mut.entityId,
        data: mut.conflict.serverRecord,
        serverUpdatedAt: mut.conflict.serverUpdatedAt,
        localUpdatedAt: new Date().toISOString(),
        syncState: 'synced',
      });
      const resolved: OutboxMutation = { ...mut, status: 'synced', conflict: null, lastError: null };
      await this.store.putOutbox(resolved);
      return resolved;
    }

    const requeued: OutboxMutation = {
      ...mut,
      status: 'pending',
      forceOverwrite: true,
      expectedUpdatedAt: mut.conflict.serverUpdatedAt,
      nextRetryAt: 0,
      lastError: null,
    };
    await this.store.putOutbox(requeued);
    return requeued;
  }

  async onSessionChange(activeUserId: string | null): Promise<void> {
    if (!activeUserId) return;
    await this.store.clearOtherUsers(activeUserId);
  }

  async syncWorkspace(userId: string, workspaceId: string, nowMs = Date.now()): Promise<SyncRunSummary> {
    const summary: SyncRunSummary = { processed: 0, synced: 0, conflicts: 0, deferred: 0, failed: 0 };
    if (!this.online || this.syncing) return summary;

    this.syncing = true;
    try {
      const queue = await this.store.listOutbox(userId, workspaceId);
      for (const item of queue) {
        if (item.status === 'synced' || item.status === 'conflict' || item.status === 'failed') continue;
        if (item.nextRetryAt > nowMs) {
          summary.deferred++;
          continue;
        }

        if (item.dependsOnKey) {
          const dep = await this.store.getOutbox(item.dependsOnKey);
          if (dep && dep.status !== 'synced') {
            summary.deferred++;
            continue;
          }
        }

        summary.processed++;
        await this.store.putOutbox({ ...item, status: 'syncing' });

        try {
          const res = await this.transport.syncMutation(item);
          if (res.status === 'synced') {
            await this.store.putCache({
              userId: item.userId,
              workspaceId: item.workspaceId,
              entityType: item.entityType,
              entityId: res.entity_id,
              data: res.record,
              serverUpdatedAt: res.updated_at,
              localUpdatedAt: res.updated_at,
              syncState: 'synced',
            });
            await this.store.putOutbox({
              ...item,
              status: 'synced',
              conflict: null,
              lastError: null,
            });
            summary.synced++;
          } else {
            const conflict = {
              idempotencyKey: item.idempotencyKey,
              entityType: item.entityType,
              entityId: item.entityId,
              localPayload: item.payload,
              serverRecord: res.server_record,
              serverUpdatedAt: res.server_updated_at,
              detectedAt: new Date(nowMs).toISOString(),
            };
            const prevCache = await this.store.getCache(item.userId, item.workspaceId, item.entityType, item.entityId);
            if (prevCache) {
              await this.store.putCache({ ...prevCache, syncState: 'conflict' });
            }
            await this.store.putOutbox({
              ...item,
              status: 'conflict',
              conflict,
              lastError: 'Server version changed since local draft was created',
            });
            summary.conflicts++;
          }
        } catch (err) {
          const isTransient = err instanceof SyncTransportError ? err.transient : true;
          const nextAttempts = item.attempts + 1;
          if (!isTransient || nextAttempts >= item.maxAttempts) {
            const prevCache = await this.store.getCache(item.userId, item.workspaceId, item.entityType, item.entityId);
            if (prevCache) {
              await this.store.putCache({ ...prevCache, syncState: 'failed' });
            }
            await this.store.putOutbox({
              ...item,
              status: 'failed',
              attempts: nextAttempts,
              lastError: err instanceof Error ? err.message : String(err),
            });
            summary.failed++;
          } else {
            const backoffMs = Math.min(60_000, 1000 * Math.pow(2, item.attempts));
            await this.store.putOutbox({
              ...item,
              status: 'pending',
              attempts: nextAttempts,
              nextRetryAt: nowMs + backoffMs,
              lastError: err instanceof Error ? err.message : String(err),
            });
            summary.deferred++;
          }
        }
      }
    } finally {
      this.syncing = false;
    }
    return summary;
  }
}
