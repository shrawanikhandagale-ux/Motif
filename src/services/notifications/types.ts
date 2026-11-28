export type NotificationType =
  | 'invite_received'
  | 'invite_accepted'
  | 'invite_declined'
  | 'invite_revoked'
  | 'project_assigned'
  | 'project_unassigned'
  | 'deliverable_submitted'
  | 'deliverable_review_ready'
  | 'review_feedback_posted'
  | 'inquiry_received'
  | 'billing_updated'
  | 'system_alert';

export interface NotificationItem {
  id: string;
  workspace_id: string | null;
  type: NotificationType;
  title: string;
  body: string;
  action_url: string;
  entity_type: string | null;
  entity_id: string | null;
  is_read: boolean;
  read_at: string | null;
  created_at: string;
}

export interface NotificationPage {
  items: NotificationItem[];
  unread_count: number;
  total_count: number;
  has_more: boolean;
  limit: number;
  offset: number;
}

export interface NotificationPreferences {
  user_id: string;
  in_app_invitations: boolean;
  in_app_projects: boolean;
  in_app_deliverables: boolean;
  in_app_marketplace: boolean;
  email_digest: boolean;
  updated_at: string;
}

export type RealtimeConnectionState =
  | 'disconnected'
  | 'connecting'
  | 'subscribed'
  | 'reconnecting'
  | 'error';

export interface NotificationStateSnapshot {
  userId: string | null;
  items: NotificationItem[];
  unreadCount: number;
  connectionState: RealtimeConnectionState;
  lastSyncedAt: string | null;
}

export type NotificationStateListener = (snapshot: NotificationStateSnapshot) => void;
