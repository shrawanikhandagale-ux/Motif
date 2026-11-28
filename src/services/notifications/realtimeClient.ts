import type { NotificationItem, RealtimeConnectionState } from './types';

export interface RealtimeTransport {
  onopen: (() => void) | null;
  onmessage: ((ev: { data: string }) => void) | null;
  onerror: ((ev: unknown) => void) | null;
  onclose: (() => void) | null;
  send(data: string): void;
  close(): void;
}

export interface RealtimeClientOptions {
  supabaseUrl: string;
  anonKey: string;
  userId: string;
  accessToken: string;
  onEvent: (eventType: 'INSERT' | 'UPDATE' | 'DELETE', record: Partial<NotificationItem>, oldRecord?: Partial<NotificationItem>) => void;
  onRecovered?: () => Promise<void> | void;
  onStateChange?: (state: RealtimeConnectionState) => void;
  createSocket?: (url: string) => RealtimeTransport;
  heartbeatMs?: number;
  reconnectBaseMs?: number;
  maxReconnectMs?: number;
}

export class NotificationRealtimeClient {
  private readonly opts: RealtimeClientOptions;
  private ws: RealtimeTransport | null = null;
  private refCounter = 0;
  private heartbeatTimer: ReturnType<typeof setInterval> | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectAttempt = 0;
  private closedByCaller = false;
  private joinedOnce = false;
  private readonly seenEvents = new Set<string>();
  private state: RealtimeConnectionState = 'disconnected';

  constructor(opts: RealtimeClientOptions) {
    this.opts = opts;
  }

  getState(): RealtimeConnectionState {
    return this.state;
  }

  connect(): void {
    if (this.ws || this.closedByCaller) return;
    this.setState(this.reconnectAttempt > 0 ? 'reconnecting' : 'connecting');

    const base = this.opts.supabaseUrl.replace(/\/+$/, '').replace(/^http/, 'ws');
    const wsUrl = `${base}/realtime/v1/websocket?apikey=${encodeURIComponent(this.opts.anonKey)}&vsn=1.0.0`;
    const sock = this.opts.createSocket
      ? this.opts.createSocket(wsUrl)
      : (new WebSocket(wsUrl) as unknown as RealtimeTransport);

    this.ws = sock;
    const topic = `realtime:public:notifications:user_id=eq.${this.opts.userId}`;

    sock.onopen = () => {
      if (this.closedByCaller || this.ws !== sock) return;
      this.reconnectAttempt = 0;
      this.sendMessage(topic, 'phx_join', {
        config: {
          broadcast: { self: false },
          presence: { key: '' },
          postgres_changes: [
            {
              event: '*',
              schema: 'public',
              table: 'notifications',
              filter: `user_id=eq.${this.opts.userId}`,
            },
          ],
        },
        access_token: this.opts.accessToken,
      });

      const hbMs = this.opts.heartbeatMs ?? 25000;
      this.clearHeartbeat();
      this.heartbeatTimer = setInterval(() => {
        if (this.ws === sock) {
          this.sendMessage('phoenix', 'heartbeat', {});
        }
      }, hbMs);
    };

    sock.onmessage = (ev) => {
      if (this.closedByCaller || this.ws !== sock) return;
      let msg: { topic?: string; event?: string; payload?: Record<string, unknown> };
      try {
        msg = JSON.parse(ev.data);
      } catch {
        return;
      }

      if (msg.event === 'phx_reply' && msg.topic === topic) {
        const status = (msg.payload as { status?: string } | undefined)?.status;
        if (status === 'ok') {
          this.setState('subscribed');
          const wasReconnect = this.joinedOnce;
          this.joinedOnce = true;
          if (wasReconnect && this.opts.onRecovered) {
            void this.opts.onRecovered();
          }
        } else {
          this.setState('error');
        }
        return;
      }

      if (msg.event === 'postgres_changes') {
        const data = (msg.payload as { data?: Record<string, unknown> } | undefined)?.data;
        if (!data) return;
        const type = data.type as 'INSERT' | 'UPDATE' | 'DELETE' | undefined;
        const record = (data.record ?? {}) as Partial<NotificationItem> & { user_id?: string };
        const oldRecord = (data.old_record ?? {}) as Partial<NotificationItem> & { user_id?: string };
        const targetUser = record.user_id ?? oldRecord.user_id;
        if (targetUser && targetUser !== this.opts.userId) return;

        const commitTs = String(data.commit_timestamp ?? '');
        const recId = String(record.id ?? oldRecord.id ?? '');
        if (type && recId) {
          const eventKey = `${type}:${recId}:${commitTs}:${record.is_read ?? ''}`;
          if (this.seenEvents.has(eventKey)) return;
          this.seenEvents.add(eventKey);
          if (this.seenEvents.size > 500) {
            const first = this.seenEvents.values().next().value;
            if (first) this.seenEvents.delete(first);
          }
          this.opts.onEvent(type, record, oldRecord);
        }
      }
    };

    sock.onerror = () => {
      if (this.closedByCaller || this.ws !== sock) return;
      this.setState('error');
    };

    sock.onclose = () => {
      if (this.ws === sock) {
        this.ws = null;
      }
      this.clearHeartbeat();
      if (this.closedByCaller) {
        this.setState('disconnected');
        return;
      }
      this.scheduleReconnect();
    };
  }

  disconnect(): void {
    this.closedByCaller = true;
    this.clearHeartbeat();
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.ws) {
      try {
        this.ws.close();
      } catch {
        // ignore close errors
      }
      this.ws = null;
    }
    this.seenEvents.clear();
    this.setState('disconnected');
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer || this.closedByCaller) return;
    this.reconnectAttempt += 1;
    const base = this.opts.reconnectBaseMs ?? 500;
    const max = this.opts.maxReconnectMs ?? 15000;
    const delay = Math.min(max, base * Math.pow(2, Math.min(this.reconnectAttempt - 1, 5)));
    this.setState('reconnecting');
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (!this.closedByCaller) {
        this.connect();
      }
    }, delay);
  }

  private clearHeartbeat(): void {
    if (this.heartbeatTimer) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }
  }

  private sendMessage(topic: string, event: string, payload: Record<string, unknown>): void {
    if (!this.ws) return;
    this.refCounter += 1;
    this.ws.send(JSON.stringify({ topic, event, payload, ref: String(this.refCounter) }));
  }

  private setState(next: RealtimeConnectionState): void {
    if (this.state === next) return;
    this.state = next;
    this.opts.onStateChange?.(next);
  }
}
