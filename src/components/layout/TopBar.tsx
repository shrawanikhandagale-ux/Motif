import React, { useEffect, useRef, useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { Sun, Moon, Search, Bell, LogOut, CheckCheck, X, Building2, Plus, Check, WifiOff, RefreshCw, AlertTriangle } from 'lucide-react';
import { useTheme } from '../../app/providers/ThemeProvider';
import { useAuth } from '../../app/providers/AuthProvider';
import { useWorkspace } from '../../app/providers/WorkspaceProvider';
import { useStudioData } from '../../app/providers/StudioDataProvider';
import { NotificationService, type NotificationItem } from '../../services/notifications';
import { isSupabaseConfigured } from '../../lib/supabase';

interface TopBarProps {
  onOpenSearch?: () => void;
}

export const TopBar: React.FC<TopBarProps> = ({ onOpenSearch }) => {
  const { resolvedTheme, toggleTheme } = useTheme();
  const { profile, user, session, signOut } = useAuth();
  const { workspaces, activeWorkspace, setActiveWorkspaceId, createStudioWorkspace } = useWorkspace();
  const studioData = useStudioData();
  const navigate = useNavigate();

  const [wsOpen, setWsOpen] = useState(false);
  const [offlineOpen, setOfflineOpen] = useState(false);
  const [newStudioName, setNewStudioName] = useState('');
  const [wsCreating, setWsCreating] = useState(false);
  const [wsError, setWsError] = useState<string | null>(null);
  const [notifOpen, setNotifOpen] = useState(false);
  const [notifications, setNotifications] = useState<NotificationItem[]>([]);
  const [unreadCount, setUnreadCount] = useState(0);
  const notifSvcRef = useRef<NotificationService | null>(null);

  useEffect(() => {
    const url = (import.meta.env.VITE_SUPABASE_URL as string | undefined)?.trim();
    const key = (import.meta.env.VITE_SUPABASE_ANON_KEY as string | undefined)?.trim();
    if (!isSupabaseConfigured || !url || !key || !user?.id || !session?.access_token) {
      notifSvcRef.current?.stop();
      notifSvcRef.current = null;
      setNotifications([]);
      setUnreadCount(0);
      return;
    }

    const svc = new NotificationService({ supabaseUrl: url, anonKey: key });
    notifSvcRef.current = svc;
    const unsub = svc.subscribe((snap) => {
      setNotifications(snap.items);
      setUnreadCount(snap.unreadCount);
    });
    void svc.start(user.id, session.access_token).catch(() => {});

    return () => {
      unsub();
      svc.stop();
      if (notifSvcRef.current === svc) notifSvcRef.current = null;
    };
  }, [user?.id, session?.access_token]);

  const handleLabel = profile?.handle ? `@${profile.handle}` : user?.email ?? '@studio';
  const initials = (profile?.full_name ?? user?.email ?? 'MT')
    .split(/\s+/)
    .map((p) => p[0])
    .join('')
    .slice(0, 2)
    .toUpperCase();

  const handleSignOut = async () => {
    await signOut();
    navigate('/login', { replace: true });
  };

  const handleCreateStudio = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newStudioName.trim()) return;
    setWsError(null);
    setWsCreating(true);
    try {
      const slugBase = newStudioName
        .trim()
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, '-')
        .replace(/^-|-$/g, '')
        .slice(0, 32);
      const slug = `${slugBase.length >= 3 ? slugBase : 'studio'}-${Date.now().toString(36).slice(-4)}`;
      await createStudioWorkspace(newStudioName.trim(), slug);
      setNewStudioName('');
      setWsOpen(false);
    } catch (err) {
      setWsError((err as Error).message);
    } finally {
      setWsCreating(false);
    }
  };

  return (
    <header className="border-b-2 border-[var(--line)] bg-[var(--bg)] px-4 sm:px-6 py-2.5 shrink-0 flex items-center justify-between gap-4 sticky top-0 z-20 select-none">
      {/* Left: Mobile brand mark + Workspace Switcher */}
      <div className="flex items-center gap-3 relative">
        <Link
          to="/"
          className="md:hidden font-display font-extrabold text-2xl tracking-tighter text-[var(--ink)]"
        >
          motif.
        </Link>
        <button
          type="button"
          onClick={() => setWsOpen((o) => !o)}
          aria-label="Switch workspace"
          className="flex items-center gap-2 px-2.5 py-1 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] font-mono text-xs hover:bg-[var(--card-subtle)] transition-colors cursor-pointer shadow-hard-sm"
        >
          <Building2 className="w-3.5 h-3.5 text-[var(--ox)]" />
          <span className="font-bold truncate max-w-[140px]">{activeWorkspace?.name ?? 'Workspace'}</span>
          <span className="text-[9px] uppercase px-1 border border-[var(--line)] opacity-75">
            {activeWorkspace?.type ?? 'personal'}
          </span>
        </button>

        {wsOpen && (
          <div className="absolute left-0 top-full mt-2 w-72 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] shadow-hard z-40 p-3 space-y-3">
            <div className="flex items-center justify-between border-b border-[var(--line)] pb-2">
              <span className="font-mono text-[10px] font-bold uppercase tracking-wider">Workspaces</span>
              <button type="button" onClick={() => setWsOpen(false)} aria-label="Close workspace menu" className="cursor-pointer">
                <X className="w-3.5 h-3.5" />
              </button>
            </div>
            <div className="space-y-1 max-h-48 overflow-y-auto">
              {workspaces.map((w) => (
                <button
                  key={w.id}
                  type="button"
                  onClick={() => {
                    setActiveWorkspaceId(w.id);
                    setWsOpen(false);
                  }}
                  className={`w-full flex items-center justify-between px-2.5 py-1.5 border text-left font-mono text-xs cursor-pointer ${
                    w.id === activeWorkspace?.id
                      ? 'border-[var(--line)] bg-[var(--acid)] text-[#171717] font-bold'
                      : 'border-transparent hover:border-[var(--line)]'
                  }`}
                >
                  <span className="truncate">{w.name}</span>
                  <span className="flex items-center gap-1 text-[10px] uppercase opacity-75">
                    {w.type}
                    {w.id === activeWorkspace?.id && <Check className="w-3 h-3" />}
                  </span>
                </button>
              ))}
            </div>
            <form onSubmit={handleCreateStudio} className="pt-2 border-t border-[var(--line)] space-y-2">
              <span className="font-mono text-[10px] uppercase font-bold opacity-75 block">New Studio Workspace</span>
              {wsError && <p className="font-mono text-[10px] text-[var(--ox)]">{wsError}</p>}
              <div className="flex gap-1.5">
                <input
                  type="text"
                  value={newStudioName}
                  onChange={(e) => setNewStudioName(e.target.value)}
                  placeholder="Studio name..."
                  className="flex-1 min-w-0 px-2 py-1 border-2 border-[var(--line)] bg-[var(--bg)] font-mono text-xs"
                />
                <button
                  type="submit"
                  disabled={wsCreating || !newStudioName.trim()}
                  className="px-2 py-1 border-2 border-[var(--line)] bg-[var(--ink)] text-[var(--bg)] font-mono text-xs font-bold cursor-pointer disabled:opacity-50 flex items-center gap-1"
                >
                  <Plus className="w-3 h-3" />
                  Create
                </button>
              </div>
            </form>
          </div>
        )}
      </div>

      {/* Right: Minimal utility controls (Offline/Sync, Search, Updates, Theme, Profile) */}
      <div className="flex items-center gap-2">
        {studioData &&
          (!studioData.offlineStatus.isOnline ||
            studioData.offlineStatus.syncing ||
            studioData.offlineStatus.pendingCount > 0 ||
            studioData.offlineStatus.conflicts.length > 0) && (
            <div className="relative">
              <button
                type="button"
                onClick={() => setOfflineOpen((o) => !o)}
                className={`flex items-center gap-1.5 px-2.5 py-1 border-2 border-[var(--line)] font-mono text-[11px] font-bold shadow-hard-sm cursor-pointer ${
                  studioData.offlineStatus.conflicts.length > 0
                    ? 'bg-[var(--ox)] text-white'
                    : !studioData.offlineStatus.isOnline
                    ? 'bg-[var(--card-subtle)] text-[var(--ink)]'
                    : 'bg-[var(--acid)] text-[#171717]'
                }`}
              >
                {studioData.offlineStatus.conflicts.length > 0 ? (
                  <AlertTriangle className="w-3.5 h-3.5" />
                ) : !studioData.offlineStatus.isOnline ? (
                  <WifiOff className="w-3.5 h-3.5" />
                ) : (
                  <RefreshCw className={`w-3.5 h-3.5 ${studioData.offlineStatus.syncing ? 'animate-spin' : ''}`} />
                )}
                <span>
                  {studioData.offlineStatus.conflicts.length > 0
                    ? `${studioData.offlineStatus.conflicts.length} conflict`
                    : !studioData.offlineStatus.isOnline
                    ? `${studioData.offlineStatus.isCachedData ? 'Cached · ' : ''}Offline (${studioData.offlineStatus.pendingCount})`
                    : studioData.offlineStatus.syncing
                    ? 'Syncing...'
                    : `${studioData.offlineStatus.pendingCount} queued`}
                </span>
              </button>

              {offlineOpen && (
                <div className="absolute right-0 mt-2 w-80 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] shadow-hard z-40 p-3 space-y-2 font-mono text-xs">
                  <div className="flex items-center justify-between border-b border-[var(--line)] pb-1.5">
                    <span className="font-bold uppercase text-[10px]">Offline Sync Status</span>
                    <button type="button" onClick={() => setOfflineOpen(false)} className="cursor-pointer">
                      <X className="w-3.5 h-3.5" />
                    </button>
                  </div>
                  {studioData.offlineStatus.lastError && (
                    <p className="text-[11px] text-[var(--ox)]">{studioData.offlineStatus.lastError}</p>
                  )}
                  {studioData.offlineStatus.conflicts.map((c) => (
                    <div key={c.idempotencyKey} className="p-2 border border-[var(--line)] bg-[var(--card-subtle)] space-y-1.5">
                      <div className="font-bold text-[11px]">Conflict on {c.entityType}</div>
                      <div className="flex gap-2">
                        <button
                          type="button"
                          onClick={() => void studioData.resolveOfflineConflict(c.idempotencyKey, 'keep_local')}
                          className="px-2 py-0.5 border border-[var(--line)] bg-[var(--acid)] text-[#171717] text-[10px] font-bold cursor-pointer"
                        >
                          Keep Mine
                        </button>
                        <button
                          type="button"
                          onClick={() => void studioData.resolveOfflineConflict(c.idempotencyKey, 'keep_server')}
                          className="px-2 py-0.5 border border-[var(--line)] bg-[var(--bg)] text-[10px] cursor-pointer"
                        >
                          Use Server
                        </button>
                      </div>
                    </div>
                  ))}
                  {studioData.offlineStatus.isOnline && studioData.offlineStatus.pendingCount > 0 && (
                    <button
                      type="button"
                      onClick={() => void studioData.syncOfflineNow()}
                      className="w-full py-1 border-2 border-[var(--line)] bg-[var(--ink)] text-[var(--bg)] text-[11px] font-bold cursor-pointer"
                    >
                      Sync Now
                    </button>
                  )}
                </div>
              )}
            </div>
          )}
        <button
          type="button"
          onClick={onOpenSearch}
          className="flex items-center gap-2 px-3 py-1.5 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] font-mono text-xs hover:bg-[var(--card-subtle)] transition-colors cursor-pointer shadow-hard-sm"
          title="Quick search (⌘K)"
        >
          <Search className="w-3.5 h-3.5 opacity-70" />
          <span className="hidden sm:inline opacity-75">Search…</span>
          <kbd className="text-[10px] px-1 bg-[var(--card-subtle)] border border-[var(--line)]">⌘K</kbd>
        </button>

        <div className="relative">
          <button
            type="button"
            onClick={() => setNotifOpen((o) => !o)}
            aria-label="Notifications"
            className="p-1.5 sm:p-2 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] hover:bg-[var(--acid)] transition-colors cursor-pointer shadow-hard-sm relative flex items-center justify-center"
          >
            <Bell className="w-4 h-4" />
            {unreadCount > 0 && (
              <span className="min-w-4 h-4 px-1 bg-[var(--ox)] text-white border border-[var(--line)] font-mono text-[9px] font-bold flex items-center justify-center absolute -top-1.5 -right-1.5">
                {unreadCount > 9 ? '9+' : unreadCount}
              </span>
            )}
          </button>

          {notifOpen && (
            <div className="absolute right-0 mt-2 w-80 max-h-96 overflow-y-auto border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] shadow-hard z-40">
              <div className="p-3 border-b-2 border-[var(--line)] flex items-center justify-between">
                <span className="font-mono text-xs font-bold uppercase">Notifications ({unreadCount})</span>
                <div className="flex items-center gap-2">
                  {unreadCount > 0 && (
                    <button
                      type="button"
                      onClick={() => void notifSvcRef.current?.markAllRead()}
                      className="font-mono text-[10px] underline hover:text-[var(--ox)] flex items-center gap-1 cursor-pointer"
                    >
                      <CheckCheck className="w-3 h-3" />
                      Mark all
                    </button>
                  )}
                  <button type="button" onClick={() => setNotifOpen(false)} aria-label="Close notifications" className="cursor-pointer">
                    <X className="w-3.5 h-3.5" />
                  </button>
                </div>
              </div>
              {notifications.length === 0 ? (
                <div className="p-4 font-mono text-xs opacity-70 text-center">No notifications yet.</div>
              ) : (
                <div className="divide-y divide-[var(--line)]">
                  {notifications.slice(0, 8).map((n) => (
                    <div key={n.id} className={`p-3 space-y-1 ${n.is_read ? 'opacity-70' : 'bg-[var(--card-subtle)]'}`}>
                      <div className="flex items-start justify-between gap-2">
                        <span className="font-mono text-xs font-bold">{n.title}</span>
                        <button
                          type="button"
                          onClick={() => void notifSvcRef.current?.dismiss(n.id)}
                          aria-label="Dismiss notification"
                          className="opacity-60 hover:opacity-100 cursor-pointer"
                        >
                          <X className="w-3 h-3" />
                        </button>
                      </div>
                      <p className="font-mono text-[11px] opacity-80">{n.body}</p>
                      {!n.is_read && (
                        <button
                          type="button"
                          onClick={() => void notifSvcRef.current?.markRead(n.id)}
                          className="font-mono text-[10px] underline text-[var(--ox)] cursor-pointer"
                        >
                          Mark read
                        </button>
                      )}
                    </div>
                  ))}
                </div>
              )}
            </div>
          )}
        </div>

        <button
          type="button"
          onClick={toggleTheme}
          aria-label="Toggle theme"
          className="p-1.5 sm:p-2 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] hover:bg-[var(--acid)] hover:text-[#171717] transition-colors cursor-pointer shadow-hard-sm flex items-center justify-center"
        >
          {resolvedTheme === 'dark' ? <Sun className="w-4 h-4" /> : <Moon className="w-4 h-4" />}
        </button>

        <div className="flex items-center gap-2 pl-2 border-l-2 border-[var(--line)]">
          <div className="w-7 h-7 sm:w-8 sm:h-8 border-2 border-[var(--line)] bg-[var(--acid)] text-[#171717] font-display font-extrabold flex items-center justify-center text-xs shadow-hard-sm select-none">
            {initials}
          </div>
          <div className="hidden sm:block font-mono text-xs text-[var(--ink)] leading-tight">
            <span className="font-bold block text-[11px]">{handleLabel}</span>
          </div>
          <button
            type="button"
            onClick={handleSignOut}
            aria-label="Sign out"
            title="Sign out"
            className="p-1.5 border-2 border-[var(--line)] bg-[var(--card-bg)] text-[var(--ink)] hover:bg-[var(--ox)] hover:text-white transition-colors cursor-pointer shadow-hard-sm flex items-center justify-center"
          >
            <LogOut className="w-3.5 h-3.5" />
          </button>
        </div>
      </div>
    </header>
  );
};

export default TopBar;
