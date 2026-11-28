import { NotificationRealtimeClient, type RealtimeTransport } from './realtimeClient';
import type {
  NotificationItem,
  NotificationPage,
  NotificationPreferences,
  NotificationStateListener,
  NotificationStateSnapshot,
  RealtimeConnectionState,
} from './types';

export interface NotificationServiceConfig {
  supabaseUrl: string;
  anonKey: string;
  fetchImpl?: typeof fetch;
  createSocket?: (url: string) => RealtimeTransport;
}

export class NotificationService {
  private readonly supabaseUrl: string;
  private readonly anonKey: string;
  private readonly fetchFn: typeof fetch;
  private readonly createSocket?: (url: string) => RealtimeTransport;

  private userId: string | null = null;
  private accessToken: string | null = null;
  private items: NotificationItem[] = [];
  private unreadCount = 0;
  private connectionState: RealtimeConnectionState = 'disconnected';
  private lastSyncedAt: string | null = null;
  private realtime: NotificationRealtimeClient | null = null;
  private readonly listeners = new Set<NotificationStateListener>();

  constructor(config: NotificationServiceConfig) {
    this.supabaseUrl = config.supabaseUrl.replace(/\/+$/, '');
    this.anonKey = config.anonKey;
    this.fetchFn = config.fetchImpl ?? fetch;
    this.createSocket = config.createSocket;
  }

  subscribe(listener: NotificationStateListener): () => void {
    this.listeners.add(listener);
    listener(this.getSnapshot());
    return () => {
      this.listeners.delete(listener);
    };
  }

  getSnapshot(): NotificationStateSnapshot {
    return {
      userId: this.userId,
      items: [...this.items],
      unreadCount: this.unreadCount,
      connectionState: this.connectionState,
      lastSyncedAt: this.lastSyncedAt,
    };
  }

  async start(userId: string, accessToken: string): Promise<NotificationPage> {
    if (this.userId !== userId || this.accessToken !== accessToken) {
      this.stopRealtime();
      this.items = [];
      this.unreadCount = 0;
      this.lastSyncedAt = null;
    }
    this.userId = userId;
    this.accessToken = accessToken;

    const page = await this.fetchPage(20, 0, false);

    this.realtime = new NotificationRealtimeClient({
      supabaseUrl: this.supabaseUrl,
      anonKey: this.anonKey,
      userId,
      accessToken,
      createSocket: this.createSocket,
      onEvent: (eventType, record, oldRecord) => this.handleRealtimeEvent(eventType, record, oldRecord),
      onRecovered: async () => {
        await this.fetchPage(20, 0, false);
      },
      onStateChange: (state) => {
        this.connectionState = state;
        this.notifyListeners();
      },
    });
    this.realtime.connect();
    return page;
  }

  stop(): void {
    this.stopRealtime();
    this.userId = null;
    this.accessToken = null;
    this.items = [];
    this.unreadCount = 0;
    this.connectionState = 'disconnected';
    this.lastSyncedAt = null;
    this.notifyListeners();
  }

  async fetchPage(limit = 20, offset = 0, unreadOnly = false): Promise<NotificationPage> {
    const page = await this.rpc<NotificationPage>('list_notifications', {
      p_limit: limit,
      p_offset: offset,
      p_unread_only: unreadOnly,
    });
    if (offset === 0 && !unreadOnly) {
      this.items = page.items;
    }
    this.unreadCount = page.unread_count;
    this.lastSyncedAt = new Date().toISOString();
    this.notifyListeners();
    return page;
  }

  async fetchUnreadCount(): Promise<number> {
    const count = await this.rpc<number>('get_unread_notification_count', {});
    this.unreadCount = count;
    this.notifyListeners();
    return count;
  }

  async markRead(notificationId: string): Promise<boolean> {
    const updated = await this.rpc<boolean>('mark_notification_read', {
      p_notification_id: notificationId,
    });
    if (updated) {
      const target = this.items.find((n) => n.id === notificationId);
      if (target && !target.is_read) {
        target.is_read = true;
        target.read_at = new Date().toISOString();
        this.unreadCount = Math.max(0, this.unreadCount - 1);
        this.notifyListeners();
      }
    }
    return updated;
  }

  async markAllRead(workspaceId?: string | null): Promise<number> {
    const count = await this.rpc<number>('mark_all_notifications_read', {
      p_workspace_id: workspaceId ?? null,
    });
    const now = new Date().toISOString();
    this.items = this.items.map((n) =>
      !workspaceId || n.workspace_id === workspaceId
        ? { ...n, is_read: true, read_at: n.read_at ?? now }
        : n,
    );
    if (!workspaceId) {
      this.unreadCount = 0;
    } else {
      await this.fetchUnreadCount();
    }
    this.notifyListeners();
    return count;
  }

  async dismiss(notificationId: string): Promise<boolean> {
    const deleted = await this.rpc<boolean>('dismiss_notification', {
      p_notification_id: notificationId,
    });
    if (deleted) {
      const existing = this.items.find((n) => n.id === notificationId);
      this.items = this.items.filter((n) => n.id !== notificationId);
      if (existing && !existing.is_read) {
        this.unreadCount = Math.max(0, this.unreadCount - 1);
      }
      this.notifyListeners();
    }
    return deleted;
  }

  async getPreferences(): Promise<NotificationPreferences> {
    return this.rpc<NotificationPreferences>('get_notification_preferences', {});
  }

  async updatePreferences(
    patch: Partial<Omit<NotificationPreferences, 'user_id' | 'updated_at'>>,
  ): Promise<NotificationPreferences> {
    return this.rpc<NotificationPreferences>('update_notification_preferences', {
      p_in_app_invitations: patch.in_app_invitations ?? null,
      p_in_app_projects: patch.in_app_projects ?? null,
      p_in_app_deliverables: patch.in_app_deliverables ?? null,
      p_in_app_marketplace: patch.in_app_marketplace ?? null,
      p_email_digest: patch.email_digest ?? null,
    });
  }

  private handleRealtimeEvent(
    eventType: 'INSERT' | 'UPDATE' | 'DELETE',
    record: Partial<NotificationItem>,
    oldRecord?: Partial<NotificationItem>,
  ): void {
    if (eventType === 'INSERT' && record.id) {
      if (this.items.some((n) => n.id === record.id)) return;
      this.items = [record as NotificationItem, ...this.items];
      if (!record.is_read) {
        this.unreadCount += 1;
      }
      this.notifyListeners();
      return;
    }

    if (eventType === 'UPDATE' && record.id) {
      const idx = this.items.findIndex((n) => n.id === record.id);
      if (idx >= 0) {
        const prev = this.items[idx];
        this.items[idx] = { ...prev, ...record };
        if (!prev.is_read && record.is_read) {
          this.unreadCount = Math.max(0, this.unreadCount - 1);
        }
        this.notifyListeners();
      }
      return;
    }

    if (eventType === 'DELETE') {
      const id = oldRecord?.id ?? record.id;
      if (!id) return;
      const prev = this.items.find((n) => n.id === id);
      if (prev) {
        this.items = this.items.filter((n) => n.id !== id);
        if (!prev.is_read) {
          this.unreadCount = Math.max(0, this.unreadCount - 1);
        }
        this.notifyListeners();
      }
    }
  }

  private stopRealtime(): void {
    if (this.realtime) {
      this.realtime.disconnect();
      this.realtime = null;
    }
  }

  private notifyListeners(): void {
    const snap = this.getSnapshot();
    for (const listener of this.listeners) {
      listener(snap);
    }
  }

  private async rpc<T>(fnName: string, body: Record<string, unknown>): Promise<T> {
    if (!this.accessToken) {
      throw new Error('Not authenticated');
    }
    const res = await this.fetchFn(`${this.supabaseUrl}/rest/v1/rpc/${fnName}`, {
      method: 'POST',
      headers: {
        apikey: this.anonKey,
        Authorization: `Bearer ${this.accessToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      const errText = await res.text();
      throw new Error(`RPC ${fnName} failed (${res.status}): ${errText.slice(0, 200)}`);
    }
    return (await res.json()) as T;
  }
}
