import { ClientRecord, DeliverableRecord, DeliverableStage } from '../../../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';

export async function getClients(workspaceId?: string): Promise<ClientRecord[]> {
  if (!isSupabaseConfigured || !workspaceId) return [];
  const sb = getSupabaseClient();
  const { data, error } = await sb
    .from('clients')
    .select('id, name, industry, status, contact_email, notes')
    .eq('workspace_id', workspaceId)
    .is('deleted_at', null)
    .order('created_at', { ascending: false });
  if (error) throw new Error(error.message);
  return (data ?? []).map((c) => ({
    id: String(c.id),
    name: String(c.name),
    industry: String(c.industry),
    status: c.status as ClientRecord['status'],
    activeProjectsCount: 0,
    contactEmail: String(c.contact_email),
    monthlyRetainer: 0,
    notes: c.notes ? String(c.notes) : undefined,
  }));
}

export async function getTasks(workspaceId?: string): Promise<DeliverableRecord[]> {
  if (!isSupabaseConfigured || !workspaceId) return [];
  const sb = getSupabaseClient();
  const { data, error } = await sb
    .from('deliverables')
    .select('id, title, client_id, client_name, status, scope_tag, due_date')
    .eq('workspace_id', workspaceId)
    .is('deleted_at', null)
    .order('created_at', { ascending: false });
  if (error) throw new Error(error.message);
  return (data ?? []).map((d) => ({
    id: String(d.id),
    title: String(d.title),
    clientId: String(d.client_id ?? ''),
    clientName: String(d.client_name),
    status: d.status as DeliverableStage,
    dueDate: d.due_date ? String(d.due_date) : undefined,
  }));
}

export async function submitDeliverableForReview(
  deliverableId: string,
  assetIds: string[] = [],
  summary?: string,
): Promise<string> {
  const sb = getSupabaseClient();
  const { data, error } = await sb.rpc('submit_deliverable_for_review', {
    p_deliverable_id: deliverableId,
    p_asset_ids: assetIds,
    p_summary: summary ?? null,
  });
  if (error) throw new Error(error.message);
  return String(data);
}

export async function reviewDeliverable(
  deliverableId: string,
  decision: 'approved' | 'changes_requested',
  feedback?: string,
): Promise<void> {
  const sb = getSupabaseClient();
  const { error } = await sb.rpc('review_deliverable', {
    p_deliverable_id: deliverableId,
    p_decision: decision,
    p_feedback: feedback ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function reportToAnalyze(workspaceId: string, _clientName: string): Promise<boolean> {
  if (!isSupabaseConfigured) return false;
  const sb = getSupabaseClient();
  const { error } = await sb.from('workspace_telemetry_events').select('id').eq('workspace_id', workspaceId).limit(1);
  return !error;
}
