import { MetricInsight, DepartmentId } from '../../../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';

export async function getMetrics(workspaceId?: string) {
  if (!isSupabaseConfigured || !workspaceId) return [];
  const sb = getSupabaseClient();
  const { data, error } = await sb
    .from('workspace_telemetry_events')
    .select('id, entity_type, entity_id, event_type, from_stage, to_stage, metadata, created_at')
    .eq('workspace_id', workspaceId)
    .order('created_at', { ascending: false })
    .limit(50);
  if (error) throw new Error(error.message);
  return data ?? [];
}

export async function getInsights(workspaceId?: string): Promise<MetricInsight[]> {
  if (!isSupabaseConfigured || !workspaceId) return [];
  const sb = getSupabaseClient();
  const { data, error } = await sb
    .from('loopback_insights')
    .select('id, insight_type, title, evidence_text, target_department, action_route, action_label, severity, is_resolved, calculated_at')
    .eq('workspace_id', workspaceId)
    .order('calculated_at', { ascending: false });
  if (error) throw new Error(error.message);
  return (data ?? []).map((row) => ({
    id: String(row.id),
    headline: String(row.title ?? 'Studio Insight'),
    stat: String(row.severity ?? 'info'),
    departmentOrigin: (row.target_department as DepartmentId) ?? 'learn',
    suggestedAction: String(row.evidence_text ?? row.action_label ?? ''),
    recommendPathId: undefined,
  }));
}

export async function loopBackToLearn(workspaceId: string, pathId: string, headline: string): Promise<boolean> {
  if (!isSupabaseConfigured) return false;
  const sb = getSupabaseClient();
  const { error } = await sb.from('loopback_insights').insert({
    workspace_id: workspaceId,
    insight_type: 'skill_execution_gap',
    title: headline,
    evidence_text: 'Triggered from Analyze & Grow',
    target_department: 'learn',
    action_route: `/learn/paths/${pathId}`,
    action_label: 'Review Path',
    severity: 'info',
  });
  return !error;
}
