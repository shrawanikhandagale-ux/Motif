import { ProjectRecord, AssetRecord, AssetHandoffRecord, AssetType, AssetStatus } from '../../../types';
import { getSupabaseClient, isSupabaseConfigured } from '../../../lib/supabase';

export interface UploadAssetInput {
  supabaseUrl?: string;
  accessToken?: string;
  workspaceId: string;
  projectId: string;
  file: Blob & { name?: string };
  filename?: string;
  title: string;
  type: AssetType;
  fileFormat?: string;
  status?: AssetStatus;
  signal?: AbortSignal;
  onProgress?: (percent: number) => void;
}

function putFileWithProgress(
  url: string,
  file: Blob,
  mimeType: string,
  signal?: AbortSignal,
  onProgress?: (percent: number) => void,
): Promise<void> {
  if (typeof XMLHttpRequest === 'undefined') {
    return fetch(url, {
      method: 'PUT',
      headers: { 'Content-Type': mimeType },
      body: file,
      signal,
    }).then(async (res) => {
      if (!res.ok) {
        throw new Error(`Storage upload failed (${res.status})`);
      }
      onProgress?.(100);
    });
  }

  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open('PUT', url);
    xhr.setRequestHeader('Content-Type', mimeType);

    const onAbort = () => {
      xhr.abort();
      reject(new DOMException('Upload cancelled', 'AbortError'));
    };
    if (signal) {
      if (signal.aborted) {
        reject(new DOMException('Upload cancelled', 'AbortError'));
        return;
      }
      signal.addEventListener('abort', onAbort, { once: true });
    }

    xhr.upload.onprogress = (ev) => {
      if (ev.lengthComputable && ev.total > 0) {
        onProgress?.(Math.min(99, Math.round((ev.loaded / ev.total) * 100)));
      }
    };
    xhr.onload = () => {
      signal?.removeEventListener('abort', onAbort);
      if (xhr.status >= 200 && xhr.status < 300) {
        onProgress?.(100);
        resolve();
      } else {
        reject(new Error(`Storage upload failed (${xhr.status})`));
      }
    };
    xhr.onerror = () => {
      signal?.removeEventListener('abort', onAbort);
      reject(new Error('Network error during storage upload'));
    };
    xhr.onabort = () => {
      signal?.removeEventListener('abort', onAbort);
      reject(new DOMException('Upload cancelled', 'AbortError'));
    };
    xhr.send(file);
  });
}

export const createService = {
  async getProjects(workspaceId?: string, statusFilter?: string): Promise<ProjectRecord[]> {
    if (!isSupabaseConfigured || !workspaceId) return [];
    const sb = getSupabaseClient();
    let q = sb
      .from('projects')
      .select('*')
      .eq('workspace_id', workspaceId)
      .is('deleted_at', null)
      .order('updated_at', { ascending: false });
    if (statusFilter && statusFilter !== 'all') {
      q = q.eq('status', statusFilter);
    }
    const { data, error } = await q;
    if (error) throw new Error(error.message);
    return (data ?? []).map((p) => ({
      id: String(p.id),
      title: String(p.title),
      department: 'create',
      status: p.status as ProjectRecord['status'],
      clientName: p.client_name ? String(p.client_name) : undefined,
      briefId: p.brief_id ? String(p.brief_id) : undefined,
      tags: Array.isArray(p.tags) ? (p.tags as string[]) : [],
      updatedAt: String(p.updated_at),
      summary: String(p.summary ?? ''),
    }));
  },

  async getProject(id: string): Promise<ProjectRecord | null> {
    if (!isSupabaseConfigured) return null;
    const sb = getSupabaseClient();
    const { data, error } = await sb.from('projects').select('*').eq('id', id).is('deleted_at', null).maybeSingle();
    if (error) throw new Error(error.message);
    if (!data) return null;
    return {
      id: String(data.id),
      title: String(data.title),
      department: 'create',
      status: data.status as ProjectRecord['status'],
      clientName: data.client_name ? String(data.client_name) : undefined,
      briefId: data.brief_id ? String(data.brief_id) : undefined,
      tags: Array.isArray(data.tags) ? (data.tags as string[]) : [],
      updatedAt: String(data.updated_at),
      summary: String(data.summary ?? ''),
    };
  },

  async createProjectFromBrief(
    workspaceId: string,
    briefId: string | null,
    title: string,
    summary?: string,
  ): Promise<string> {
    const sb = getSupabaseClient();
    const { data, error } = await sb.rpc('create_project_from_brief', {
      p_workspace_id: workspaceId,
      p_title: title,
      p_brief_id: briefId,
      p_summary: summary ?? null,
    });
    if (error) throw new Error(error.message);
    return String(data);
  },

  async updateProjectStatus(projectId: string, status: ProjectRecord['status']): Promise<void> {
    const sb = getSupabaseClient();
    const { error } = await sb.from('projects').update({ status }).eq('id', projectId);
    if (error) throw new Error(error.message);
  },

  async deleteProject(projectId: string): Promise<boolean> {
    const sb = getSupabaseClient();
    const { error } = await sb.rpc('soft_delete', { p_table: 'projects', p_id: projectId });
    if (error) throw new Error(error.message);
    return true;
  },

  async getAssets(workspaceId?: string, projectId?: string): Promise<AssetRecord[]> {
    if (!isSupabaseConfigured || !workspaceId) return [];
    const sb = getSupabaseClient();
    let q = sb.from('assets').select('*').eq('workspace_id', workspaceId).is('deleted_at', null).order('created_at', { ascending: false });
    if (projectId) q = q.eq('project_id', projectId);
    const { data, error } = await q;
    if (error) throw new Error(error.message);
    return (data ?? []).map((a) => ({
      id: String(a.id),
      title: String(a.title),
      type: (a.type as AssetRecord['type']) ?? 'graphic',
      projectId: String(a.project_id),
      department: 'create',
      fileFormat: String(a.file_format),
      status: a.status as AssetRecord['status'],
      createdAt: String(a.created_at),
      updatedAt: String(a.updated_at),
    }));
  },

  async uploadAsset(input: UploadAssetInput): Promise<{ asset_id: string; storage_path: string }> {
    const baseUrl = (input.supabaseUrl ?? (import.meta.env.VITE_SUPABASE_URL as string | undefined) ?? '').replace(/\/+$/, '');
    let token = input.accessToken;
    if (!token) {
      const sb = getSupabaseClient();
      const { data } = await sb.auth.getSession();
      token = data.session?.access_token;
    }
    if (!baseUrl || !token) {
      throw new Error('Authentication and Supabase URL are required to upload assets.');
    }

    const filename = input.filename ?? input.file.name ?? 'asset.bin';
    const mimeType = input.file.type || 'application/octet-stream';
    const fileFormat =
      input.fileFormat?.trim() ||
      (filename.includes('.') ? filename.split('.').pop()?.toUpperCase() ?? 'BIN' : 'BIN');

    const callEdge = async (payload: Record<string, unknown>) => {
      const res = await fetch(`${baseUrl}/functions/v1/asset-upload`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${token}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify(payload),
      });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) {
        throw new Error(String((json as { error?: string }).error ?? `asset-upload failed (${res.status})`));
      }
      return json as Record<string, unknown>;
    };

    input.onProgress?.(5);
    const reserved = await callEdge({
      action: 'reserve',
      workspace_id: input.workspaceId,
      project_id: input.projectId,
      file_size_bytes: input.file.size,
      mime_type: mimeType,
      filename,
    });

    const reservationId = String(reserved.reservation_id);
    const storagePath = String(reserved.storage_path);
    const signedUrl = String((reserved.signed_upload as { signedUrl?: string } | undefined)?.signedUrl ?? '');
    if (!signedUrl) {
      await callEdge({ action: 'release', reservation_id: reservationId }).catch(() => {});
      throw new Error('Missing signed upload URL');
    }

    try {
      await putFileWithProgress(signedUrl, input.file, mimeType, input.signal, (pct) => {
        input.onProgress?.(Math.max(10, Math.min(95, pct)));
      });

      const committed = await callEdge({
        action: 'commit',
        reservation_id: reservationId,
        title: input.title.trim(),
        type: input.type,
        file_format: fileFormat,
        status: input.status ?? 'ready',
      });
      input.onProgress?.(100);
      return { asset_id: String(committed.asset_id), storage_path: storagePath };
    } catch (err) {
      await callEdge({ action: 'release', reservation_id: reservationId }).catch(() => {});
      throw err;
    }
  },

  async deployAsset(workspaceId: string, assetId: string, projectId: string, notes?: string): Promise<AssetHandoffRecord> {
    const sb = getSupabaseClient();
    const { data, error } = await sb
      .from('asset_handoffs')
      .insert({ workspace_id: workspaceId, asset_id: assetId, to_department: 'market', status: 'available', notes: notes ?? null })
      .select('*')
      .single();
    if (error || !data) throw new Error(error?.message ?? 'Deploy failed');
    return {
      id: String(data.id),
      assetId: String(data.asset_id),
      projectId,
      fromDepartment: 'create',
      toDepartment: 'market',
      status: (data.status as AssetHandoffRecord['status']) ?? 'available',
      deployedAt: String(data.deployed_at),
      notes: data.notes ? String(data.notes) : undefined,
    };
  },
};

export default createService;
