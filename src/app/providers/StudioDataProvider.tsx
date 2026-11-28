import React, { createContext, useCallback, useContext, useEffect, useRef, useState } from 'react';
import { getSupabaseClient, isSupabaseConfigured } from '../../lib/supabase';
import { createService } from '../../modules/create/services/createService';
import {
  IndexedDBOfflineStore,
  OfflineSyncEngine,
  createSupabaseSyncTransport,
  type OutboxMutation,
} from '../../services/offline';
import { useAuth } from './AuthProvider';
import { useWorkspace } from './WorkspaceProvider';
import {
  AssetHandoffRecord,
  AssetRecord,
  CampaignRecord,
  ClientRecord,
  ConnectionRecord,
  ConnectionStatus,
  ContentPostRecord,
  DeliverableRecord,
  DeliverableStage,
  DepartmentId,
  DeployedAssetView,
  Enrolment,
  HandoffStatus,
  ProgressItem,
  Project,
} from '../../types';

export interface StudioDataContextValue {
  loading: boolean;
  error: string | null;
  enrolments: Enrolment[];
  completedItems: ProgressItem[];
  unlockedSkills: string[];
  projects: Project[];
  savedResourceIds: string[];
  completedChecklistIds: string[];
  assets: AssetRecord[];
  handoffs: AssetHandoffRecord[];
  clients: ClientRecord[];
  campaigns: CampaignRecord[];
  deliverables: DeliverableRecord[];
  posts: ContentPostRecord[];
  connections: ConnectionRecord[];
  enrol: (pathId: string) => Enrolment;
  completeLesson: (lessonId: string, skillIdToUnlock?: string) => void;
  uncompleteLesson: (lessonId: string) => void;
  completeBrief: (briefId: string, skillsUnlocked?: string[]) => void;
  unlockSkills: (skillIds: string[]) => void;
  isCompleted: (targetId: string) => boolean;
  isSkillUnlocked: (skillId: string) => boolean;
  createProjectFromBrief: (briefId: string, title: string, tags?: string[]) => Project;
  createProject: (props: Partial<Project> & { title: string }) => Project;
  updateProjectStatus: (projectId: string, status: Project['status']) => Project | null;
  deleteProject: (projectId: string) => boolean;
  toggleSaveResource: (resourceId: string) => boolean;
  toggleChecklistItem: (
    briefId: string,
    itemId: string,
    allBriefItemIds: string[],
    skillsUnlocked?: string[],
    projectId?: string,
  ) => boolean;
  isChecklistCompleted: (itemId: string) => boolean;
  getAssets: (projectId?: string) => AssetRecord[];
  getAsset: (id: string) => AssetRecord | null;
  createAsset: (props: Partial<AssetRecord> & { title: string; projectId: string }) => AssetRecord;
  uploadAsset: (input: {
    projectId: string;
    file: File;
    title: string;
    type: AssetRecord['type'];
    fileFormat?: string;
    signal?: AbortSignal;
    onProgress?: (percent: number) => void;
  }) => Promise<{ asset_id: string; storage_path: string }>;
  deleteAsset: (id: string) => boolean;
  deployAssetToMarket: (assetId: string, notes?: string) => { success: boolean; handoff?: AssetHandoffRecord; error?: string };
  getDeployedAssets: (toDept?: DepartmentId) => DeployedAssetView[];
  isAssetDeployed: (assetId: string) => boolean;
  updateHandoffStatus: (handoffId: string, status: HandoffStatus) => AssetHandoffRecord | null;
  getClients: () => ClientRecord[];
  getClient: (id: string) => ClientRecord | null;
  createClient: (props: Partial<ClientRecord> & { name: string; contactEmail: string }) => ClientRecord;
  updateClient: (id: string, props: Partial<ClientRecord>) => ClientRecord | null;
  deleteClient: (id: string) => boolean;
  getDeliverables: (clientId?: string) => DeliverableRecord[];
  getDeliverable: (id: string) => DeliverableRecord | null;
  createDeliverable: (props: Partial<DeliverableRecord> & { title: string; clientName: string }) => DeliverableRecord;
  updateDeliverableStage: (id: string, stage: DeliverableStage) => DeliverableRecord | null;
  updateDeliverable: (id: string, props: Partial<DeliverableRecord>) => DeliverableRecord | null;
  deleteDeliverable: (id: string) => boolean;
  getCampaigns: (clientId?: string) => CampaignRecord[];
  getCampaign: (id: string) => CampaignRecord | null;
  createCampaign: (props: Partial<CampaignRecord> & { title: string }) => CampaignRecord;
  updateCampaign: (id: string, props: Partial<CampaignRecord>) => CampaignRecord | null;
  updateCampaignStatus: (id: string, status: CampaignRecord['status']) => CampaignRecord | null;
  attachAssetToCampaign: (campaignId: string, assetId: string) => boolean;
  attachCampaignToClient: (campaignId: string, clientId: string, clientName: string) => boolean;
  createPost: (props: Omit<ContentPostRecord, 'id'> & { id?: string }) => ContentPostRecord;
  updatePost: (id: string, updates: Partial<ContentPostRecord>) => ContentPostRecord | null;
  deletePost: (id: string) => boolean;
  updateConnectionStatus: (id: string, status: ConnectionStatus) => ConnectionRecord | null;
  staffNotes: Record<string, { notes: string; updatedAt: string | null }>;
  saveDeliverableStaffNote: (deliverableId: string, notes: string, expectedUpdatedAt?: string | null) => Promise<void>;
  offlineStatus: {
    isOnline: boolean;
    syncing: boolean;
    isCachedData: boolean;
    pendingCount: number;
    conflicts: OutboxMutation[];
    lastError: string | null;
  };
  syncOfflineNow: () => Promise<void>;
  resolveOfflineConflict: (idempotencyKey: string, choice: 'keep_local' | 'keep_server') => Promise<void>;
  refresh: () => void;
}

const StudioDataContext = createContext<StudioDataContextValue | null>(null);

export const StudioDataProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const { user } = useAuth();
  const { activeWorkspace, activeRole } = useWorkspace();

  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [enrolments, setEnrolments] = useState<Enrolment[]>([]);
  const [completedItems, setCompletedItems] = useState<ProgressItem[]>([]);
  const [unlockedSkills, setUnlockedSkills] = useState<string[]>([]);
  const [projects, setProjects] = useState<Project[]>([]);
  const [savedResourceIds, setSavedResourceIds] = useState<string[]>([]);
  const [completedChecklistIds, setCompletedChecklistIds] = useState<string[]>([]);
  const [assets, setAssets] = useState<AssetRecord[]>([]);
  const [handoffs, setHandoffs] = useState<AssetHandoffRecord[]>([]);
  const [clients, setClients] = useState<ClientRecord[]>([]);
  const [campaigns, setCampaigns] = useState<CampaignRecord[]>([]);
  const [deliverables, setDeliverables] = useState<DeliverableRecord[]>([]);
  const [posts, setPosts] = useState<ContentPostRecord[]>([]);
  const [connections, setConnections] = useState<ConnectionRecord[]>([]);
  const [staffNotes, setStaffNotes] = useState<Record<string, { notes: string; updatedAt: string | null }>>({});

  const wsId = activeWorkspace?.id ?? null;
  const uid = user?.id ?? null;
  const mountedRef = useRef(true);

  const [isOnline, setIsOnline] = useState<boolean>(
    typeof navigator !== 'undefined' ? navigator.onLine : true,
  );
  const [offlineSyncing, setOfflineSyncing] = useState(false);
  const [isCachedData, setIsCachedData] = useState(false);
  const [pendingCount, setPendingCount] = useState(0);
  const [offlineConflicts, setOfflineConflicts] = useState<OutboxMutation[]>([]);
  const [offlineLastError, setOfflineLastError] = useState<string | null>(null);

  const offlineStoreRef = useRef<IndexedDBOfflineStore | null>(null);
  const offlineEngineRef = useRef<OfflineSyncEngine | null>(null);
  const checklistRowByItemRef = useRef<Map<string, { id: string; updatedAt: string | null }>>(new Map());

  if (!offlineStoreRef.current && typeof indexedDB !== 'undefined') {
    const store = new IndexedDBOfflineStore();
    offlineStoreRef.current = store;
    offlineEngineRef.current = new OfflineSyncEngine(store, createSupabaseSyncTransport());
  }

  const refreshOutboxState = useCallback(async () => {
    const store = offlineStoreRef.current;
    if (!store || !uid || !wsId) {
      setPendingCount(0);
      setOfflineConflicts([]);
      return;
    }
    const items = await store.listOutbox(uid, wsId);
    const pending = items.filter((m) => m.status === 'pending' || m.status === 'syncing' || m.status === 'failed');
    const conflicts = items.filter((m) => m.status === 'conflict');
    if (mountedRef.current) {
      setPendingCount(pending.length);
      setOfflineConflicts(conflicts);
      const errMut = items.find((m) => m.lastError);
      setOfflineLastError(errMut?.lastError ?? null);
    }
  }, [uid, wsId]);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    // Preserve other users' IndexedDB queues across sign-out/account switches; only refresh active user's scope.
    void refreshOutboxState();
  }, [uid, wsId, refreshOutboxState]);

  const hydrateFromOfflineCache = useCallback(async (targetUid: string, targetWsId: string) => {
    const store = offlineStoreRef.current;
    if (!store) return;
    const cached = await store.listCache(targetUid, targetWsId);
    if (!mountedRef.current) return;

    const cachedProjects: Project[] = [];
    const cachedPosts: ContentPostRecord[] = [];
    const cachedNotes: Record<string, { notes: string; updatedAt: string | null }> = {};
    const cachedChk: string[] = [];

    for (const entry of cached) {
      if (entry.entityType === 'project') {
        const d = entry.data as Record<string, unknown>;
        cachedProjects.push({
          id: entry.entityId,
          title: String(d.title ?? 'Cached Project'),
          department: 'create',
          status: (d.status as Project['status']) ?? 'draft',
          clientName: d.client_name ? String(d.client_name) : undefined,
          tags: Array.isArray(d.tags) ? (d.tags as string[]) : [],
          updatedAt: entry.serverUpdatedAt ?? entry.localUpdatedAt,
          summary: String(d.summary ?? ''),
        });
      } else if (entry.entityType === 'content_post') {
        const d = entry.data as Record<string, unknown>;
        cachedPosts.push({
          id: entry.entityId,
          title: String(d.title ?? 'Cached Post'),
          caption: d.caption ? String(d.caption) : undefined,
          channel: (d.channel as ContentPostRecord['channel']) ?? 'Instagram',
          scheduledDate: String(d.scheduled_date ?? new Date().toISOString().slice(0, 10)),
          status: (d.status as ContentPostRecord['status']) ?? 'idea',
          campaignId: d.campaign_id ? String(d.campaign_id) : undefined,
        });
      } else if (entry.entityType === 'deliverable_staff_note') {
        const d = entry.data as Record<string, unknown>;
        cachedNotes[entry.entityId] = {
          notes: String(d.notes ?? ''),
          updatedAt: entry.serverUpdatedAt,
        };
      } else if (entry.entityType === 'checklist_item') {
        const d = entry.data as Record<string, unknown>;
        if (d.is_completed) cachedChk.push(String(d.brief_deliverable_id ?? entry.entityId));
      }
    }

    setProjects(cachedProjects);
    setPosts(cachedPosts);
    setStaffNotes(cachedNotes);
    if (cachedChk.length > 0) setCompletedChecklistIds(cachedChk);
    setIsCachedData(true);
  }, []);

  const loadAll = useCallback(async () => {
    if (!isSupabaseConfigured || !uid || !wsId) {
      setEnrolments([]);
      setCompletedItems([]);
      setUnlockedSkills([]);
      setProjects([]);
      setSavedResourceIds([]);
      setCompletedChecklistIds([]);
      setAssets([]);
      setHandoffs([]);
      setClients([]);
      setCampaigns([]);
      setDeliverables([]);
      setPosts([]);
      setConnections([]);
      setStaffNotes({});
      setIsCachedData(false);
      return;
    }

    if (!isOnline) {
      await hydrateFromOfflineCache(uid, wsId);
      return;
    }

    const isStaffRole = activeRole === 'owner' || activeRole === 'admin' || activeRole === 'member';
    setLoading(true);
    try {
      const sb = getSupabaseClient();
      const [
        progRes,
        skillsRes,
        savedRes,
        projRes,
        chkRes,
        assetRes,
        handoffRes,
        cliRes,
        finRes,
        cmpRes,
        delivRes,
        postRes,
        connRes,
        notesRes,
      ] = await Promise.all([
        sb.from('user_progress').select('*').eq('user_id', uid),
        sb.from('user_skills').select('skill_id').eq('user_id', uid),
        sb.from('user_saved_resources').select('resource_id').eq('user_id', uid),
        sb.from('projects').select('*').eq('workspace_id', wsId).is('deleted_at', null).order('updated_at', { ascending: false }),
        sb.from('project_checklist_items').select('*').eq('workspace_id', wsId),
        sb.from('assets').select('*').eq('workspace_id', wsId).is('deleted_at', null).order('created_at', { ascending: false }),
        sb.from('asset_handoffs').select('*').eq('workspace_id', wsId),
        sb.from('clients').select('*').eq('workspace_id', wsId).is('deleted_at', null).order('created_at', { ascending: false }),
        sb.from('client_financials').select('*').eq('workspace_id', wsId),
        sb.from('campaigns').select('*').eq('workspace_id', wsId).is('deleted_at', null).order('created_at', { ascending: false }),
        sb.from('deliverables').select('*').eq('workspace_id', wsId).is('deleted_at', null).order('created_at', { ascending: false }),
        sb.from('content_posts').select('*').eq('workspace_id', wsId).order('scheduled_date', { ascending: true }),
        sb.from('channel_connections').select('id, workspace_id, channel, account_handle, status').eq('workspace_id', wsId),
        isStaffRole
          ? sb.from('deliverable_staff_notes').select('deliverable_id, notes, updated_at').eq('workspace_id', wsId)
          : Promise.resolve({ data: [] as Record<string, unknown>[], error: null }),
      ]);

      if (!mountedRef.current) return;

      const progRows = progRes.data ?? [];
      setEnrolments(
        progRows
          .filter((r) => r.entity_type === 'path')
          .map((r) => ({
            id: String(r.id),
            pathId: String(r.entity_id),
            enrolledAt: String(r.completed_at),
            status: 'active',
          })),
      );
      setCompletedItems(
        progRows
          .filter((r) => r.entity_type !== 'path')
          .map((r) => ({
            id: String(r.id),
            type: r.entity_type === 'checklist_item' ? 'checklist' : (r.entity_type as ProgressItem['type']),
            targetId: String(r.entity_id),
            completedAt: String(r.completed_at),
          })),
      );
      setUnlockedSkills((skillsRes.data ?? []).map((s) => String(s.skill_id)));
      setSavedResourceIds((savedRes.data ?? []).map((s) => String(s.resource_id)));

      const mappedProjects: Project[] = (projRes.data ?? []).map((p) => ({
        id: String(p.id),
        title: String(p.title),
        department: 'create',
        status: p.status as Project['status'],
        clientName: p.client_name ? String(p.client_name) : undefined,
        briefId: p.brief_id ? String(p.brief_id) : undefined,
        tags: Array.isArray(p.tags) ? (p.tags as string[]) : [],
        updatedAt: String(p.updated_at),
        summary: String(p.summary ?? ''),
      }));
      setProjects(mappedProjects);

      const chkMap = new Map<string, { id: string; updatedAt: string | null }>();
      for (const c of chkRes.data ?? []) {
        const key = String(c.brief_deliverable_id ?? c.id);
        chkMap.set(key, { id: String(c.id), updatedAt: c.updated_at ? String(c.updated_at) : null });
      }
      checklistRowByItemRef.current = chkMap;

      setCompletedChecklistIds(
        (chkRes.data ?? []).filter((c) => c.is_completed).map((c) => String(c.brief_deliverable_id ?? c.id)),
      );

      setAssets(
        (assetRes.data ?? []).map((a) => ({
          id: String(a.id),
          title: String(a.title),
          type: (a.type as AssetRecord['type']) ?? 'graphic',
          projectId: String(a.project_id),
          department: 'create',
          fileFormat: String(a.file_format),
          status: a.status as AssetRecord['status'],
          createdAt: String(a.created_at),
          updatedAt: String(a.updated_at),
        })),
      );

      setHandoffs(
        (handoffRes.data ?? []).map((h) => ({
          id: String(h.id),
          assetId: String(h.asset_id),
          projectId: String(h.project_id ?? ''),
          fromDepartment: 'create',
          toDepartment: (h.to_department as DepartmentId) ?? 'market',
          status: (h.status as HandoffStatus) ?? 'available',
          deployedAt: String(h.deployed_at),
          notes: h.notes ? String(h.notes) : undefined,
        })),
      );

      const finByClient = new Map<string, number>();
      for (const f of finRes.data ?? []) {
        finByClient.set(String(f.client_id), Math.round(Number(f.monthly_retainer_cents ?? 0) / 100));
      }
      const delivRows = delivRes.data ?? [];
      setClients(
        (cliRes.data ?? []).map((c) => ({
          id: String(c.id),
          name: String(c.name),
          industry: String(c.industry),
          status: c.status as ClientRecord['status'],
          activeProjectsCount: delivRows.filter((d) => d.client_id === c.id && d.status !== 'Done').length,
          contactEmail: String(c.contact_email),
          monthlyRetainer: finByClient.get(String(c.id)) ?? 0,
          notes: c.notes ? String(c.notes) : undefined,
        })),
      );

      setCampaigns(
        (cmpRes.data ?? []).map((c) => ({
          id: String(c.id),
          title: String(c.title),
          channel: c.channel as CampaignRecord['channel'],
          status: c.status as CampaignRecord['status'],
          dateNotice: c.date_notice ? String(c.date_notice) : 'Scheduled',
          reach: String(c.reach_label ?? '—'),
          clientId: c.client_id ? String(c.client_id) : undefined,
          description: c.description ? String(c.description) : undefined,
        })),
      );

      setDeliverables(
        delivRows.map((d) => ({
          id: String(d.id),
          title: String(d.title),
          clientId: String(d.client_id ?? ''),
          clientName: String(d.client_name),
          projectId: d.project_id ? String(d.project_id) : undefined,
          status: d.status as DeliverableStage,
          dueDate: d.due_date ? String(d.due_date) : undefined,
        })),
      );

      setPosts(
        (postRes.data ?? []).map((p) => ({
          id: String(p.id),
          title: String(p.title),
          caption: p.caption ? String(p.caption) : undefined,
          channel: p.channel as ContentPostRecord['channel'],
          scheduledDate: String(p.scheduled_date),
          status: p.status as ContentPostRecord['status'],
          campaignId: p.campaign_id ? String(p.campaign_id) : undefined,
        })),
      );

      setConnections(
        (connRes.data ?? []).map((c) => ({
          id: String(c.id),
          channel: c.channel as ConnectionRecord['channel'],
          name: String(c.channel),
          handle: c.account_handle ? String(c.account_handle) : undefined,
          status: c.status as ConnectionStatus,
        })),
      );

      const nextNotes: Record<string, { notes: string; updatedAt: string | null }> = {};
      for (const n of notesRes.data ?? []) {
        nextNotes[String(n.deliverable_id)] = {
          notes: String(n.notes ?? ''),
          updatedAt: n.updated_at ? String(n.updated_at) : null,
        };
      }

      // Preserve pending offline edits in IndexedDB cache and merge over server rows
      const store = offlineStoreRef.current;
      if (store) {
        const outbox = await store.listOutbox(uid, wsId);
        const pendingKeys = new Set(
          outbox
            .filter((m) => m.status !== 'synced')
            .map((m) => `${m.entityType}:${m.entityId}`),
        );
        const cachedEntries = await store.listCache(uid, wsId);
        const pendingCacheByKey = new Map(
          cachedEntries
            .filter((c) => pendingKeys.has(`${c.entityType}:${c.entityId}`))
            .map((c) => [`${c.entityType}:${c.entityId}`, c]),
        );

        for (const p of mappedProjects) {
          const key = `project:${p.id}`;
          if (!pendingKeys.has(key)) {
            await store.putCache({
              userId: uid,
              workspaceId: wsId,
              entityType: 'project',
              entityId: p.id,
              data: { title: p.title, summary: p.summary, status: p.status, tags: p.tags, client_name: p.clientName },
              serverUpdatedAt: p.updatedAt,
              localUpdatedAt: p.updatedAt,
              syncState: 'synced',
            });
          }
        }
        // Merge pending project edits / offline-created projects
        for (const [k, c] of pendingCacheByKey.entries()) {
          if (k.startsWith('project:')) {
            const d = c.data as Record<string, unknown>;
            const idx = mappedProjects.findIndex((p) => p.id === c.entityId);
            const merged: Project = {
              id: c.entityId,
              title: String(d.title ?? mappedProjects[idx]?.title ?? 'Draft Project'),
              department: 'create',
              status: (d.status as Project['status']) ?? mappedProjects[idx]?.status ?? 'draft',
              clientName: d.client_name ? String(d.client_name) : mappedProjects[idx]?.clientName,
              tags: Array.isArray(d.tags) ? (d.tags as string[]) : (mappedProjects[idx]?.tags ?? []),
              updatedAt: c.localUpdatedAt,
              summary: String(d.summary ?? mappedProjects[idx]?.summary ?? ''),
            };
            if (idx >= 0) mappedProjects[idx] = merged;
            else mappedProjects.unshift(merged);
          } else if (k.startsWith('deliverable_staff_note:')) {
            const d = c.data as Record<string, unknown>;
            nextNotes[c.entityId] = { notes: String(d.notes ?? ''), updatedAt: c.serverUpdatedAt };
          }
        }
        setProjects([...mappedProjects]);
      }

      setStaffNotes(nextNotes);
      setIsCachedData(false);
      setError(null);
    } catch (e) {
      if (mountedRef.current) {
        setError((e as Error).message);
        await hydrateFromOfflineCache(uid, wsId);
      }
    } finally {
      if (mountedRef.current) setLoading(false);
    }
  }, [uid, wsId, activeRole, isOnline, hydrateFromOfflineCache]);

  useEffect(() => {
    void loadAll();
    void refreshOutboxState();
  }, [loadAll, refreshOutboxState]);

  const syncOfflineNow = useCallback(async () => {
    const engine = offlineEngineRef.current;
    if (!engine || !uid || !wsId || !isOnline) return;
    engine.setOnline(true);
    setOfflineSyncing(true);
    try {
      const summary = await engine.syncWorkspace(uid, wsId);
      await refreshOutboxState();
      if (summary.synced > 0) {
        await loadAll();
      }
    } finally {
      if (mountedRef.current) setOfflineSyncing(false);
    }
  }, [uid, wsId, isOnline, refreshOutboxState, loadAll]);

  const resolveOfflineConflict = useCallback(
    async (idempotencyKey: string, choice: 'keep_local' | 'keep_server') => {
      const engine = offlineEngineRef.current;
      if (!engine) return;
      await engine.resolveConflict(idempotencyKey, choice);
      await refreshOutboxState();
      if (choice === 'keep_local' && isOnline) {
        await syncOfflineNow();
      } else {
        await loadAll();
      }
    },
    [refreshOutboxState, isOnline, syncOfflineNow, loadAll],
  );

  useEffect(() => {
    if (typeof window === 'undefined') return;
    const onOnline = () => {
      setIsOnline(true);
      offlineEngineRef.current?.setOnline(true);
      void syncOfflineNow();
    };
    const onOffline = () => {
      setIsOnline(false);
      offlineEngineRef.current?.setOnline(false);
    };
    window.addEventListener('online', onOnline);
    window.addEventListener('offline', onOffline);
    return () => {
      window.removeEventListener('online', onOnline);
      window.removeEventListener('offline', onOffline);
    };
  }, [syncOfflineNow]);

  const enqueueOfflineMutation = useCallback(
    (
      entityType: 'project' | 'content_post' | 'checklist_item' | 'deliverable_staff_note',
      operation: 'create' | 'update',
      entityId: string,
      payload: Record<string, unknown>,
      expectedUpdatedAt: string | null = null,
    ) => {
      const engine = offlineEngineRef.current;
      if (!engine || !uid || !wsId) return Promise.resolve();
      return engine
        .enqueueDraftMutation({
          userId: uid,
          workspaceId: wsId,
          entityType,
          entityId,
          operation,
          payload,
          expectedUpdatedAt,
        })
        .then(() => refreshOutboxState())
        .then(() => {
          if (isOnline) return syncOfflineNow();
        });
    },
    [uid, wsId, isOnline, refreshOutboxState, syncOfflineNow],
  );

  const runAsync = useCallback(
    (fn: () => Promise<void>) => {
      if (!isSupabaseConfigured || !uid) return;
      fn().catch((e) => {
        if (mountedRef.current) setError((e as Error).message);
        void loadAll();
      });
    },
    [uid, loadAll],
  );

  const enrol = useCallback(
    (pathId: string): Enrolment => {
      const item: Enrolment = { id: crypto.randomUUID(), pathId, enrolledAt: new Date().toISOString(), status: 'active' };
      setEnrolments((prev) => (prev.some((e) => e.pathId === pathId) ? prev : [...prev, item]));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('user_progress').upsert({ user_id: uid!, entity_id: pathId, entity_type: 'path' }, { onConflict: 'user_id,entity_id,entity_type' });
      });
      return item;
    },
    [uid, runAsync],
  );

  const completeLesson = useCallback(
    (lessonId: string, skillIdToUnlock?: string) => {
      setCompletedItems((prev) =>
        prev.some((i) => i.targetId === lessonId)
          ? prev
          : [...prev, { id: crypto.randomUUID(), type: 'lesson', targetId: lessonId, completedAt: new Date().toISOString() }],
      );
      if (skillIdToUnlock) {
        setUnlockedSkills((prev) => (prev.includes(skillIdToUnlock) ? prev : [...prev, skillIdToUnlock]));
      }
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('user_progress').upsert({ user_id: uid!, entity_id: lessonId, entity_type: 'lesson' }, { onConflict: 'user_id,entity_id,entity_type' });
      });
    },
    [uid, runAsync],
  );

  const uncompleteLesson = useCallback(
    (lessonId: string) => {
      setCompletedItems((prev) => prev.filter((i) => i.targetId !== lessonId));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('user_progress').delete().eq('user_id', uid!).eq('entity_id', lessonId).eq('entity_type', 'lesson');
      });
    },
    [uid, runAsync],
  );

  const completeBrief = useCallback(
    (briefId: string, skillsUnlocked: string[] = []) => {
      setCompletedItems((prev) =>
        prev.some((i) => i.targetId === briefId)
          ? prev
          : [...prev, { id: crypto.randomUUID(), type: 'brief', targetId: briefId, completedAt: new Date().toISOString() }],
      );
      if (skillsUnlocked.length > 0) {
        setUnlockedSkills((prev) => Array.from(new Set([...prev, ...skillsUnlocked])));
      }
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('user_progress').upsert({ user_id: uid!, entity_id: briefId, entity_type: 'brief' }, { onConflict: 'user_id,entity_id,entity_type' });
        if (skillsUnlocked.length > 0) {
          await sb.from('user_skills').upsert(
            skillsUnlocked.map((skill_id) => ({ user_id: uid!, skill_id })),
            { onConflict: 'user_id,skill_id' },
          );
        }
      });
    },
    [uid, runAsync],
  );

  const unlockSkills = useCallback(
    (skillIds: string[]) => {
      setUnlockedSkills((prev) => Array.from(new Set([...prev, ...skillIds])));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('user_skills').upsert(
          skillIds.map((skill_id) => ({ user_id: uid!, skill_id })),
          { onConflict: 'user_id,skill_id' },
        );
      });
    },
    [uid, runAsync],
  );

  const isCompleted = useCallback((targetId: string) => completedItems.some((i) => i.targetId === targetId), [completedItems]);
  const isSkillUnlocked = useCallback((skillId: string) => unlockedSkills.includes(skillId), [unlockedSkills]);

  const toggleSaveResource = useCallback(
    (resourceId: string) => {
      const exists = savedResourceIds.includes(resourceId);
      setSavedResourceIds((prev) => (exists ? prev.filter((id) => id !== resourceId) : [...prev, resourceId]));
      runAsync(async () => {
        const sb = getSupabaseClient();
        if (exists) {
          await sb.from('user_saved_resources').delete().eq('user_id', uid!).eq('resource_id', resourceId);
        } else {
          await sb.from('user_saved_resources').upsert({ user_id: uid!, resource_id: resourceId }, { onConflict: 'user_id,resource_id' });
        }
      });
      return !exists;
    },
    [savedResourceIds, uid, runAsync],
  );

  const toggleChecklistItem = useCallback(
    (briefId: string, itemId: string, _all: string[], skillsUnlocked: string[] = []) => {
      const done = !completedChecklistIds.includes(itemId);
      setCompletedChecklistIds((prev) => (done ? [...prev, itemId] : prev.filter((id) => id !== itemId)));
      if (done && skillsUnlocked.length > 0) unlockSkills(skillsUnlocked);
      if (wsId && briefId) {
        const chkInfo = checklistRowByItemRef.current.get(itemId);
        if (chkInfo && offlineEngineRef.current) {
          void enqueueOfflineMutation('checklist_item', 'update', chkInfo.id, { is_completed: done }, chkInfo.updatedAt);
        }
      }
      runAsync(async () => {
        const sb = getSupabaseClient();
        if (done) {
          await sb.from('user_progress').upsert({ user_id: uid!, entity_id: itemId, entity_type: 'checklist_item' }, { onConflict: 'user_id,entity_id,entity_type' });
        } else {
          await sb.from('user_progress').delete().eq('user_id', uid!).eq('entity_id', itemId).eq('entity_type', 'checklist_item');
        }
        if (wsId && briefId && !offlineEngineRef.current) {
          await sb.from('project_checklist_items').update({ is_completed: done }).eq('workspace_id', wsId).eq('brief_deliverable_id', itemId);
        }
      });
      return done;
    },
    [completedChecklistIds, uid, wsId, unlockSkills, runAsync, enqueueOfflineMutation],
  );

  const isChecklistCompleted = useCallback((itemId: string) => completedChecklistIds.includes(itemId), [completedChecklistIds]);

  const createProjectFromBrief = useCallback(
    (briefId: string, title: string, tags: string[] = ['Brief Output']): Project => {
      const id = crypto.randomUUID();
      const proj: Project = {
        id,
        title,
        department: 'create',
        status: 'in_progress',
        briefId,
        tags,
        updatedAt: new Date().toISOString(),
        summary: 'Initialized from brief',
      };
      setProjects((prev) => [proj, ...prev]);
      runAsync(async () => {
        if (!wsId) return;
        const sb = getSupabaseClient();
        await sb.rpc('create_project_from_brief', {
          p_workspace_id: wsId,
          p_title: title,
          p_brief_id: briefId,
        });
        await loadAll();
      });
      return proj;
    },
    [wsId, runAsync, loadAll],
  );

  const createProject = useCallback(
    (props: Partial<Project> & { title: string }): Project => {
      const id = crypto.randomUUID();
      const proj: Project = {
        id,
        title: props.title,
        department: props.department ?? 'create',
        status: props.status ?? 'draft',
        clientName: props.clientName,
        briefId: props.briefId,
        tags: props.tags ?? [],
        updatedAt: new Date().toISOString(),
        summary: props.summary ?? '',
      };
      setProjects((prev) => [proj, ...prev]);
      if (offlineEngineRef.current) {
        void enqueueOfflineMutation('project', 'create', id, {
          title: props.title,
          summary: props.summary ?? '',
          status: props.status ?? 'draft',
          tags: props.tags ?? [],
          client_name: props.clientName ?? 'Independent Production',
        });
      } else {
        runAsync(async () => {
          if (!wsId) return;
          const sb = getSupabaseClient();
          await sb.rpc('create_project_from_brief', {
            p_workspace_id: wsId,
            p_title: props.title,
            p_brief_id: props.briefId ?? null,
            p_summary: props.summary ?? null,
          });
          await loadAll();
        });
      }
      return proj;
    },
    [wsId, runAsync, loadAll, enqueueOfflineMutation],
  );

  const updateProjectStatus = useCallback(
    (projectId: string, status: Project['status']): Project | null => {
      let updated: Project | null = null;
      let prevUpdatedAt: string | null = null;
      setProjects((prev) =>
        prev.map((p) => {
          if (p.id === projectId) {
            prevUpdatedAt = p.updatedAt;
            updated = { ...p, status, updatedAt: new Date().toISOString() };
            return updated;
          }
          return p;
        }),
      );
      if (offlineEngineRef.current) {
        void enqueueOfflineMutation('project', 'update', projectId, { status }, prevUpdatedAt);
      } else {
        runAsync(async () => {
          const sb = getSupabaseClient();
          await sb.from('projects').update({ status }).eq('id', projectId);
        });
      }
      return updated;
    },
    [runAsync, enqueueOfflineMutation],
  );

  const deleteProject = useCallback(
    (projectId: string): boolean => {
      setProjects((prev) => prev.filter((p) => p.id !== projectId));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.rpc('soft_delete', { p_table: 'projects', p_id: projectId });
      });
      return true;
    },
    [runAsync],
  );

  const getAssets = useCallback((projectId?: string) => (projectId ? assets.filter((a) => a.projectId === projectId) : assets), [assets]);
  const getAsset = useCallback((id: string) => assets.find((a) => a.id === id) ?? null, [assets]);
  const createAsset = useCallback(
    (props: Partial<AssetRecord> & { title: string; projectId: string }): AssetRecord => {
      const now = new Date().toISOString();
      const rec: AssetRecord = {
        id: crypto.randomUUID(),
        title: props.title,
        type: props.type ?? 'graphic',
        projectId: props.projectId,
        department: props.department ?? 'create',
        fileFormat: props.fileFormat ?? 'PDF',
        status: props.status ?? 'draft',
        createdAt: now,
        updatedAt: now,
      };
      setAssets((prev) => [rec, ...prev]);
      return rec;
    },
    [],
  );

  const uploadAsset = useCallback(
    async (input: {
      projectId: string;
      file: File;
      title: string;
      type: AssetRecord['type'];
      fileFormat?: string;
      signal?: AbortSignal;
      onProgress?: (percent: number) => void;
    }) => {
      if (!wsId) throw new Error('No active workspace selected.');
      const res = await createService.uploadAsset({
        workspaceId: wsId,
        projectId: input.projectId,
        file: input.file,
        filename: input.file.name,
        title: input.title,
        type: input.type,
        fileFormat: input.fileFormat,
        signal: input.signal,
        onProgress: input.onProgress,
      });
      await loadAll();
      return res;
    },
    [wsId, loadAll],
  );

  const deleteAsset = useCallback(
    (id: string) => {
      setAssets((prev) => prev.filter((a) => a.id !== id));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.rpc('soft_delete', { p_table: 'assets', p_id: id });
      });
      return true;
    },
    [runAsync],
  );

  const deployAssetToMarket = useCallback(
    (assetId: string, notes?: string) => {
      const asset = assets.find((a) => a.id === assetId);
      const handoff: AssetHandoffRecord = {
        id: crypto.randomUUID(),
        assetId,
        projectId: asset?.projectId ?? '',
        fromDepartment: 'create',
        toDepartment: 'market',
        status: 'available',
        deployedAt: new Date().toISOString(),
        notes,
      };
      setHandoffs((prev) => [handoff, ...prev]);
      runAsync(async () => {
        if (!wsId) return;
        const sb = getSupabaseClient();
        await sb.from('asset_handoffs').insert({ workspace_id: wsId, asset_id: assetId, to_department: 'market', status: 'available', notes });
      });
      return { success: true, handoff };
    },
    [wsId, assets, runAsync],
  );

  const getDeployedAssets = useCallback(
    (toDept: DepartmentId = 'market'): DeployedAssetView[] =>
      handoffs
        .filter((h) => h.toDepartment === toDept)
        .map((h) => ({ handoff: h, asset: assets.find((a) => a.id === h.assetId) }))
        .filter((x): x is DeployedAssetView => Boolean(x.asset)),
    [handoffs, assets],
  );

  const isAssetDeployed = useCallback((assetId: string) => handoffs.some((h) => h.assetId === assetId), [handoffs]);

  const updateHandoffStatus = useCallback(
    (handoffId: string, status: HandoffStatus) => {
      let updated: AssetHandoffRecord | null = null;
      setHandoffs((prev) => prev.map((h) => (h.id === handoffId ? (updated = { ...h, status }) : h)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('asset_handoffs').update({ status }).eq('id', handoffId);
      });
      return updated;
    },
    [runAsync],
  );

  const getClients = useCallback(() => clients, [clients]);
  const getClient = useCallback((id: string) => clients.find((c) => c.id === id) ?? null, [clients]);
  const createClient = useCallback(
    (props: Partial<ClientRecord> & { name: string; contactEmail: string }): ClientRecord => {
      const rec: ClientRecord = {
        id: crypto.randomUUID(),
        name: props.name,
        industry: props.industry ?? 'Creative',
        status: props.status ?? 'active',
        activeProjectsCount: 0,
        contactEmail: props.contactEmail,
        monthlyRetainer: props.monthlyRetainer ?? 0,
        notes: props.notes,
      };
      setClients((prev) => [rec, ...prev]);
      runAsync(async () => {
        if (!wsId) return;
        const sb = getSupabaseClient();
        const { data } = await sb
          .from('clients')
          .insert({
            workspace_id: wsId,
            name: rec.name,
            industry: rec.industry,
            status: rec.status,
            contact_email: rec.contactEmail,
            notes: rec.notes ?? null,
          })
          .select('id')
          .single();
        if (data?.id && rec.monthlyRetainer) {
          await sb.from('client_financials').insert({
            workspace_id: wsId,
            client_id: data.id,
            monthly_retainer_cents: Math.round(rec.monthlyRetainer * 100),
          });
        }
        await loadAll();
      });
      return rec;
    },
    [wsId, runAsync, loadAll],
  );

  const updateClient = useCallback(
    (id: string, props: Partial<ClientRecord>) => {
      let updated: ClientRecord | null = null;
      setClients((prev) => prev.map((c) => (c.id === id ? (updated = { ...c, ...props }) : c)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('clients').update({ name: props.name, industry: props.industry, status: props.status, contact_email: props.contactEmail, notes: props.notes }).eq('id', id);
      });
      return updated;
    },
    [runAsync],
  );

  const deleteClient = useCallback(
    (id: string) => {
      setClients((prev) => prev.filter((c) => c.id !== id));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.rpc('soft_delete', { p_table: 'clients', p_id: id });
      });
      return true;
    },
    [runAsync],
  );

  const getDeliverables = useCallback((clientId?: string) => (clientId ? deliverables.filter((d) => d.clientId === clientId) : deliverables), [deliverables]);
  const getDeliverable = useCallback((id: string) => deliverables.find((d) => d.id === id) ?? null, [deliverables]);
  const createDeliverable = useCallback(
    (props: Partial<DeliverableRecord> & { title: string; clientName: string }): DeliverableRecord => {
      const rec: DeliverableRecord = {
        id: crypto.randomUUID(),
        title: props.title,
        clientId: props.clientId ?? '',
        clientName: props.clientName,
        projectId: props.projectId,
        status: props.status ?? 'Doing',
        dueDate: props.dueDate,
        notes: props.notes,
      };
      setDeliverables((prev) => [rec, ...prev]);
      runAsync(async () => {
        if (!wsId) return;
        const sb = getSupabaseClient();
        await sb.from('deliverables').insert({
          workspace_id: wsId,
          client_id: props.clientId || null,
          title: rec.title,
          client_name: rec.clientName,
          status: rec.status,
        });
        await loadAll();
      });
      return rec;
    },
    [wsId, runAsync, loadAll],
  );

  const updateDeliverableStage = useCallback(
    (id: string, stage: DeliverableStage) => {
      let updated: DeliverableRecord | null = null;
      setDeliverables((prev) => prev.map((d) => (d.id === id ? (updated = { ...d, status: stage }) : d)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('deliverables').update({ status: stage }).eq('id', id);
      });
      return updated;
    },
    [runAsync],
  );

  const updateDeliverable = useCallback(
    (id: string, props: Partial<DeliverableRecord>) => {
      let updated: DeliverableRecord | null = null;
      setDeliverables((prev) => prev.map((d) => (d.id === id ? (updated = { ...d, ...props }) : d)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('deliverables').update({ title: props.title, status: props.status }).eq('id', id);
      });
      return updated;
    },
    [runAsync],
  );

  const deleteDeliverable = useCallback(
    (id: string) => {
      setDeliverables((prev) => prev.filter((d) => d.id !== id));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.rpc('soft_delete', { p_table: 'deliverables', p_id: id });
      });
      return true;
    },
    [runAsync],
  );

  const getCampaigns = useCallback((clientId?: string) => (clientId ? campaigns.filter((c) => c.clientId === clientId) : campaigns), [campaigns]);
  const getCampaign = useCallback((id: string) => campaigns.find((c) => c.id === id) ?? null, [campaigns]);
  const createCampaign = useCallback(
    (props: Partial<CampaignRecord> & { title: string }): CampaignRecord => {
      const rec: CampaignRecord = {
        id: crypto.randomUUID(),
        title: props.title,
        channel: props.channel ?? 'instagram',
        status: props.status ?? 'planned',
        dateNotice: props.dateNotice ?? 'Scheduled',
        reach: props.reach ?? '—',
        clientId: props.clientId,
        description: props.description,
      };
      setCampaigns((prev) => [rec, ...prev]);
      runAsync(async () => {
        if (!wsId) return;
        const sb = getSupabaseClient();
        await sb.from('campaigns').insert({
          workspace_id: wsId,
          client_id: props.clientId ?? null,
          title: rec.title,
          channel: rec.channel,
          status: rec.status,
          date_notice: rec.dateNotice,
          description: rec.description ?? null,
        });
        await loadAll();
      });
      return rec;
    },
    [wsId, runAsync, loadAll],
  );

  const updateCampaign = useCallback(
    (id: string, props: Partial<CampaignRecord>) => {
      let updated: CampaignRecord | null = null;
      setCampaigns((prev) => prev.map((c) => (c.id === id ? (updated = { ...c, ...props }) : c)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('campaigns').update({ title: props.title, status: props.status, description: props.description }).eq('id', id);
      });
      return updated;
    },
    [runAsync],
  );

  const updateCampaignStatus = useCallback(
    (id: string, status: CampaignRecord['status']) => updateCampaign(id, { status }),
    [updateCampaign],
  );

  const attachAssetToCampaign = useCallback((_campaignId: string, _assetId: string) => true, []);
  const attachCampaignToClient = useCallback(
    (campaignId: string, clientId: string, clientName: string) => {
      updateCampaign(campaignId, { clientId, clientName });
      return true;
    },
    [updateCampaign],
  );

  const createPost = useCallback(
    (props: Omit<ContentPostRecord, 'id'> & { id?: string }): ContentPostRecord => {
      const rec: ContentPostRecord = { ...props, id: props.id ?? crypto.randomUUID() };
      setPosts((prev) => [...prev, rec]);
      if (offlineEngineRef.current) {
        void enqueueOfflineMutation('content_post', 'create', rec.id, {
          campaign_id: props.campaignId ?? null,
          title: rec.title,
          caption: rec.caption ?? null,
          channel: rec.channel,
          scheduled_date: rec.scheduledDate,
          status: rec.status,
        });
      } else {
        runAsync(async () => {
          if (!wsId) return;
          const sb = getSupabaseClient();
          await sb.from('content_posts').insert({
            workspace_id: wsId,
            campaign_id: props.campaignId ?? null,
            title: rec.title,
            caption: rec.caption ?? null,
            channel: rec.channel,
            scheduled_date: rec.scheduledDate,
            status: rec.status,
          });
          await loadAll();
        });
      }
      return rec;
    },
    [wsId, runAsync, loadAll, enqueueOfflineMutation],
  );

  const updatePost = useCallback(
    (id: string, updates: Partial<ContentPostRecord>) => {
      let updated: ContentPostRecord | null = null;
      let prevUpdatedAt: string | null = null;
      setPosts((prev) =>
        prev.map((p) => {
          if (p.id === id) {
            prevUpdatedAt = p.updatedAt ?? null;
            updated = { ...p, ...updates };
            return updated;
          }
          return p;
        }),
      );
      if (offlineEngineRef.current) {
        void enqueueOfflineMutation(
          'content_post',
          'update',
          id,
          {
            title: updates.title,
            caption: updates.caption,
            status: updates.status,
            scheduled_date: updates.scheduledDate,
          },
          prevUpdatedAt,
        );
      } else {
        runAsync(async () => {
          const sb = getSupabaseClient();
          await sb.from('content_posts').update({
            title: updates.title,
            caption: updates.caption,
            status: updates.status,
            scheduled_date: updates.scheduledDate,
          }).eq('id', id);
        });
      }
      return updated;
    },
    [runAsync, enqueueOfflineMutation],
  );

  const deletePost = useCallback(
    (id: string) => {
      setPosts((prev) => prev.filter((p) => p.id !== id));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('content_posts').delete().eq('id', id);
      });
      return true;
    },
    [runAsync],
  );

  const updateConnectionStatus = useCallback(
    (id: string, status: ConnectionStatus) => {
      let updated: ConnectionRecord | null = null;
      setConnections((prev) => prev.map((c) => (c.id === id ? (updated = { ...c, status }) : c)));
      runAsync(async () => {
        const sb = getSupabaseClient();
        await sb.from('channel_connections').update({ status }).eq('id', id);
      });
      return updated;
    },
    [runAsync],
  );

  const saveDeliverableStaffNote = useCallback(
    async (deliverableId: string, notes: string, expectedUpdatedAt: string | null = null) => {
      const prevAt = expectedUpdatedAt ?? staffNotes[deliverableId]?.updatedAt ?? null;
      setStaffNotes((prev) => ({
        ...prev,
        [deliverableId]: { notes, updatedAt: prevAt },
      }));
      if (offlineEngineRef.current) {
        await enqueueOfflineMutation('deliverable_staff_note', 'update', deliverableId, { notes }, prevAt);
        return;
      }
      if (!wsId) return;
      const sb = getSupabaseClient();
      const { error: nErr } = await sb.rpc('sync_offline_mutation', {
        p_workspace_id: wsId,
        p_idempotency_key: crypto.randomUUID(),
        p_entity_type: 'deliverable_staff_note',
        p_operation: 'update',
        p_entity_id: deliverableId,
        p_payload: { notes },
        p_expected_updated_at: prevAt,
        p_force_overwrite: false,
      });
      if (nErr) throw new Error(nErr.message);
    },
    [wsId, staffNotes, enqueueOfflineMutation],
  );

  return (
    <StudioDataContext.Provider
      value={{
        loading,
        error,
        enrolments,
        completedItems,
        unlockedSkills,
        projects,
        savedResourceIds,
        completedChecklistIds,
        assets,
        handoffs,
        clients,
        campaigns,
        deliverables,
        posts,
        connections,
        enrol,
        completeLesson,
        uncompleteLesson,
        completeBrief,
        unlockSkills,
        isCompleted,
        isSkillUnlocked,
        createProjectFromBrief,
        createProject,
        updateProjectStatus,
        deleteProject,
        toggleSaveResource,
        toggleChecklistItem,
        isChecklistCompleted,
        getAssets,
        getAsset,
        createAsset,
        uploadAsset,
        deleteAsset,
        deployAssetToMarket,
        getDeployedAssets,
        isAssetDeployed,
        updateHandoffStatus,
        getClients,
        getClient,
        createClient,
        updateClient,
        deleteClient,
        getDeliverables,
        getDeliverable,
        createDeliverable,
        updateDeliverableStage,
        updateDeliverable,
        deleteDeliverable,
        getCampaigns,
        getCampaign,
        createCampaign,
        updateCampaign,
        updateCampaignStatus,
        attachAssetToCampaign,
        attachCampaignToClient,
        createPost,
        updatePost,
        deletePost,
        updateConnectionStatus,
        staffNotes,
        saveDeliverableStaffNote,
        offlineStatus: {
          isOnline,
          syncing: offlineSyncing,
          isCachedData,
          pendingCount,
          conflicts: offlineConflicts,
          lastError: offlineLastError,
        },
        syncOfflineNow,
        resolveOfflineConflict,
        refresh: () => void loadAll(),
      }}
    >
      {children}
    </StudioDataContext.Provider>
  );
};

export function useStudioData(): StudioDataContextValue | null {
  return useContext(StudioDataContext);
}
