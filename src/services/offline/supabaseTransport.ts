import type { SupabaseClient } from '@supabase/supabase-js';
import { getSupabaseClient } from '../../lib/supabase';
import { SyncTransportError, type OutboxMutation, type SyncTransportResult, type SyncTransport } from './types';

export function createSupabaseSyncTransport(clientProvider: () => SupabaseClient = getSupabaseClient): SyncTransport {
  return {
    async syncMutation(mutation: OutboxMutation): Promise<SyncTransportResult> {
      const sb = clientProvider();
      const { data, error } = await sb.rpc('sync_offline_mutation', {
        p_workspace_id: mutation.workspaceId,
        p_idempotency_key: mutation.idempotencyKey,
        p_entity_type: mutation.entityType,
        p_operation: mutation.operation,
        p_entity_id: mutation.entityId,
        p_payload: mutation.payload,
        p_expected_updated_at: mutation.expectedUpdatedAt,
        p_force_overwrite: Boolean(mutation.forceOverwrite),
      });

      if (error) {
        const msg = error.message ?? 'Sync failed';
        const code = error.code ?? '';
        const permanent =
          code === '42501' ||
          code === '23505' ||
          code === '23503' ||
          code === '23514' ||
          code === 'P0002' ||
          /insufficient_privilege|not a member|not found|deleted|cannot/i.test(msg);
        throw new SyncTransportError(msg, !permanent);
      }

      return data as SyncTransportResult;
    },
  };
}
