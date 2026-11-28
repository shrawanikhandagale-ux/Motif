import { CampaignRecord } from '../../../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';

export { marketService } from './marketService';

export async function getCampaigns(workspaceId?: string): Promise<CampaignRecord[]> {
  if (!isSupabaseConfigured || !workspaceId) return [];
  const sb = getSupabaseClient();
  const { data, error } = await sb
    .from('campaigns')
    .select('id, title, channel, status, date_notice, reach_label, client_id, description')
    .eq('workspace_id', workspaceId)
    .is('deleted_at', null)
    .order('created_at', { ascending: false });
  if (error) throw new Error(error.message);
  return (data ?? []).map((c) => ({
    id: String(c.id),
    title: String(c.title),
    channel: c.channel as CampaignRecord['channel'],
    status: c.status as CampaignRecord['status'],
    dateNotice: c.date_notice ? String(c.date_notice) : 'Scheduled',
    reach: String(c.reach_label ?? '—'),
    clientId: c.client_id ? String(c.client_id) : undefined,
    description: c.description ? String(c.description) : undefined,
  }));
}
