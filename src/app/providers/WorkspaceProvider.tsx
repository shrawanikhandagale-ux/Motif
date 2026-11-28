import React, { createContext, useCallback, useContext, useEffect, useState } from 'react';
import { getSupabaseClient, isSupabaseConfigured } from '../../lib/supabase';
import { useAuth } from './AuthProvider';

export type WorkspaceRole = 'owner' | 'admin' | 'member' | 'collaborator' | 'client_reviewer';

export interface WorkspaceSummary {
  id: string;
  name: string;
  slug: string;
  type: 'personal' | 'studio';
  plan: 'free' | 'pro' | 'studio';
  plan_id: string;
  role: WorkspaceRole;
}

interface WorkspaceContextValue {
  workspaces: WorkspaceSummary[];
  activeWorkspace: WorkspaceSummary | null;
  activeRole: WorkspaceRole | null;
  loading: boolean;
  error: string | null;
  setActiveWorkspaceId: (id: string) => void;
  refreshWorkspaces: () => Promise<void>;
  createStudioWorkspace: (name: string, slug: string) => Promise<WorkspaceSummary>;
}

const WorkspaceContext = createContext<WorkspaceContextValue | null>(null);
const LAST_WS_KEY = 'motif_last_workspace_id';

export const WorkspaceProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const { user } = useAuth();
  const [workspaces, setWorkspaces] = useState<WorkspaceSummary[]>([]);
  const [activeWorkspaceId, setActiveWorkspaceIdState] = useState<string | null>(null);
  const [loading, setLoading] = useState<boolean>(false);
  const [error, setError] = useState<string | null>(null);

  const loadWorkspaces = useCallback(async () => {
    if (!isSupabaseConfigured || !user?.id) {
      setWorkspaces([]);
      setActiveWorkspaceIdState(null);
      return;
    }

    setLoading(true);
    try {
      const sb = getSupabaseClient();
      const { data: memberships, error: memErr } = await sb
        .from('workspace_members')
        .select('workspace_id, role, workspaces:workspace_id (id, name, slug, type, plan, plan_id)')
        .eq('user_id', user.id);

      if (memErr) throw new Error(memErr.message);

      const list: WorkspaceSummary[] = (memberships ?? [])
        .map((row: Record<string, unknown>) => {
          const ws = row.workspaces as Record<string, unknown> | null;
          if (!ws) return null;
          return {
            id: String(ws.id),
            name: String(ws.name),
            slug: String(ws.slug),
            type: (ws.type as 'personal' | 'studio') ?? 'personal',
            plan: (ws.plan as 'free' | 'pro' | 'studio') ?? 'free',
            plan_id: String(ws.plan_id ?? 'free'),
            role: row.role as WorkspaceRole,
          };
        })
        .filter((x): x is WorkspaceSummary => x !== null);

      setWorkspaces(list);
      setError(null);

      const remembered = typeof window !== 'undefined' ? window.localStorage.getItem(LAST_WS_KEY) : null;
      setActiveWorkspaceIdState((prev) => {
        if (prev && list.some((w) => w.id === prev)) return prev;
        if (remembered && list.some((w) => w.id === remembered)) return remembered;
        const personal = list.find((w) => w.type === 'personal');
        return personal?.id ?? list[0]?.id ?? null;
      });
    } catch (e) {
      setError((e as Error).message);
    } finally {
      setLoading(false);
    }
  }, [user?.id]);

  useEffect(() => {
    void loadWorkspaces();
  }, [loadWorkspaces]);

  const setActiveWorkspaceId = useCallback((id: string) => {
    setActiveWorkspaceIdState(id);
    if (typeof window !== 'undefined') {
      window.localStorage.setItem(LAST_WS_KEY, id);
    }
  }, []);

  const createStudioWorkspace = useCallback(
    async (name: string, slug: string): Promise<WorkspaceSummary> => {
      const sb = getSupabaseClient();
      const { data, error: rpcErr } = await sb.rpc('create_studio_workspace', {
        p_name: name.trim(),
        p_slug: slug.trim().toLowerCase(),
      });
      if (rpcErr || !data) {
        throw new Error(rpcErr?.message ?? 'Failed to create studio workspace');
      }
      await loadWorkspaces();
      const created: WorkspaceSummary = {
        id: String((data as Record<string, unknown>).id),
        name: String((data as Record<string, unknown>).name),
        slug: String((data as Record<string, unknown>).slug),
        type: 'studio',
        plan: ((data as Record<string, unknown>).plan as 'free' | 'pro' | 'studio') ?? 'free',
        plan_id: String((data as Record<string, unknown>).plan_id ?? 'free'),
        role: 'owner',
      };
      setActiveWorkspaceId(created.id);
      return created;
    },
    [loadWorkspaces, setActiveWorkspaceId],
  );

  const activeWorkspace = workspaces.find((w) => w.id === activeWorkspaceId) ?? workspaces[0] ?? null;

  return (
    <WorkspaceContext.Provider
      value={{
        workspaces,
        activeWorkspace,
        activeRole: activeWorkspace?.role ?? null,
        loading,
        error,
        setActiveWorkspaceId,
        refreshWorkspaces: loadWorkspaces,
        createStudioWorkspace,
      }}
    >
      {children}
    </WorkspaceContext.Provider>
  );
};

export function useWorkspace(): WorkspaceContextValue {
  const ctx = useContext(WorkspaceContext);
  if (!ctx) {
    throw new Error('useWorkspace must be used inside WorkspaceProvider');
  }
  return ctx;
}
