import React from 'react';
import { Navigate, useLocation } from 'react-router-dom';
import { useAuth } from '../providers/AuthProvider';

export const RequireAuth: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const { session, loading, isConfigured } = useAuth();
  const location = useLocation();

  if (loading) {
    return (
      <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)] flex items-center justify-center p-6">
        <div className="border-2 border-[var(--line)] bg-[var(--card-bg)] px-6 py-4 shadow-hard font-mono text-xs uppercase tracking-wider">
          Verifying Studio Session...
        </div>
      </div>
    );
  }

  if (!isConfigured || !session) {
    const target = `${location.pathname}${location.search}`;
    return <Navigate to={`/login?redirect=${encodeURIComponent(target)}`} replace />;
  }

  return <>{children}</>;
};

export const RedirectIfAuth: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const { session, loading } = useAuth();
  const location = useLocation();

  if (loading) {
    return (
      <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)] flex items-center justify-center p-6">
        <div className="border-2 border-[var(--line)] bg-[var(--card-bg)] px-6 py-4 shadow-hard font-mono text-xs uppercase tracking-wider">
          Loading...
        </div>
      </div>
    );
  }

  if (session) {
    const params = new URLSearchParams(location.search);
    const redirect = params.get('redirect');
    const safeTarget = redirect && redirect.startsWith('/') && !redirect.startsWith('//') ? redirect : '/home';
    return <Navigate to={safeTarget} replace />;
  }

  return <>{children}</>;
};
