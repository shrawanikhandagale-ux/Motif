export type OfflineEntityType =
  | 'project'
  | 'content_post'
  | 'checklist_item'
  | 'deliverable_staff_note';

export type OnlineOnlyAction =
  | 'binary_upload'
  | 'auth_change'
  | 'billing'
  | 'auto_publish'
  | 'invitation'
  | 'client_create'
  | 'membership_change'
  | 'reviewer_action'
  | 'role_change';

export type SyncState = 'pending' | 'syncing' | 'synced' | 'conflict' | 'failed';

export interface OfflineCacheEntry<T = Record<string, unknown>> {
  userId: string;
  workspaceId: string;
  entityType: OfflineEntityType;
  entityId: string;
  data: T;
  serverUpdatedAt: string | null;
  localUpdatedAt: string;
  syncState: SyncState;
}

export interface ConflictRecord {
  idempotencyKey: string;
  entityType: OfflineEntityType;
  entityId: string;
  localPayload: Record<string, unknown>;
  serverRecord: Record<string, unknown>;
  serverUpdatedAt: string;
  detectedAt: string;
}

export interface OutboxMutation {
  idempotencyKey: string;
  seq: number;
  userId: string;
  workspaceId: string;
  entityType: OfflineEntityType;
  entityId: string;
  operation: 'create' | 'update';
  payload: Record<string, unknown>;
  expectedUpdatedAt: string | null;
  dependsOnKey: string | null;
  forceOverwrite?: boolean;
  status: SyncState;
  attempts: number;
  maxAttempts: number;
  nextRetryAt: number;
  lastError: string | null;
  conflict: ConflictRecord | null;
  createdAt: string;
}

export type SyncTransportResult =
  | { status: 'synced'; entity_id: string; updated_at: string; record: Record<string, unknown> }
  | { status: 'conflict'; entity_id: string; server_updated_at: string; server_record: Record<string, unknown> };

export interface SyncTransport {
  syncMutation(mutation: OutboxMutation): Promise<SyncTransportResult>;
}

export class OfflineUnsupportedError extends Error {
  readonly action: OnlineOnlyAction;
  constructor(action: OnlineOnlyAction) {
    super(`Action "${action}" requires an online connection and cannot be queued offline.`);
    this.name = 'OfflineUnsupportedError';
    this.action = action;
  }
}

export class SyncTransportError extends Error {
  readonly transient: boolean;
  readonly statusCode?: number;
  constructor(message: string, transient: boolean, statusCode?: number) {
    super(message);
    this.name = 'SyncTransportError';
    this.transient = transient;
    this.statusCode = statusCode;
  }
}
