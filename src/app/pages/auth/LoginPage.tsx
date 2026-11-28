import React, { useState } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router-dom';
import { Button } from '../../../components/ui';
import { authService } from '../../../services/auth';
import { isSupabaseConfigured } from '../../../lib/supabase';

export const LoginPage: React.FC = () => {
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (!isSupabaseConfigured) {
      setError('Supabase authentication is not configured in this environment.');
      return;
    }
    setSubmitting(true);
    try {
      const { user } = await authService.signIn({ email, password });
      const redirect = searchParams.get('redirect');
      const safeRedirect = redirect && redirect.startsWith('/') && !redirect.startsWith('//') ? redirect : null;
      const onboarded = Boolean(user.user_metadata?.onboarding_completed);
      navigate(safeRedirect ?? (onboarded ? '/home' : '/onboarding'), { replace: true });
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)] p-4 sm:p-8 flex flex-col justify-center items-center font-sans">
      <div className="w-full max-w-md space-y-6">
        <div className="flex items-center justify-between border-b-2 border-[var(--line)] pb-4">
          <Link to="/landing" className="font-display font-extrabold text-2xl tracking-tight text-[var(--ink)]">
            motif.
          </Link>
          <span className="font-mono text-xs text-[var(--ox)] uppercase font-bold tracking-wider">
            Studio Sign In
          </span>
        </div>

        <form onSubmit={handleSubmit} className="border-2 border-[var(--line)] bg-[var(--card-bg)] p-6 sm:p-8 shadow-hard space-y-5">
          <div>
            <h1 className="font-display font-extrabold text-2xl tracking-tight">Welcome back.</h1>
            <p className="font-mono text-xs opacity-75 mt-1">Sign in to access your studio workspace.</p>
          </div>

          {!isSupabaseConfigured && (
            <div className="border-2 border-[var(--ox)] bg-[var(--card-subtle)] p-3 font-mono text-xs text-[var(--ox)]">
              VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY are required for live authentication.
            </div>
          )}

          {error && (
            <div role="alert" className="border-2 border-[var(--ox)] bg-[var(--card-subtle)] p-3 font-mono text-xs text-[var(--ox)]">
              {error}
            </div>
          )}

          <div className="space-y-1.5">
            <label htmlFor="login-email" className="block font-mono text-xs uppercase font-bold">
              Email
            </label>
            <input
              id="login-email"
              type="email"
              required
              autoComplete="email"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
              placeholder="you@studio.design"
            />
          </div>

          <div className="space-y-1.5">
            <div className="flex items-center justify-between">
              <label htmlFor="login-password" className="block font-mono text-xs uppercase font-bold">
                Password
              </label>
              <Link to="/forgot-password" className="font-mono text-xs underline hover:text-[var(--ox)]">
                Forgot password?
              </Link>
            </div>
            <input
              id="login-password"
              type="password"
              required
              autoComplete="current-password"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
              placeholder="••••••••••"
            />
          </div>

          <Button type="submit" variant="primary" size="md" className="w-full" disabled={submitting}>
            {submitting ? 'Signing In...' : 'Sign In'}
          </Button>

          <p className="font-mono text-xs text-center opacity-80 pt-2 border-t border-[var(--line)]">
            New to MOTIF?{' '}
            <Link to="/signup" className="font-bold underline hover:text-[var(--ox)]">
              Create an account
            </Link>
          </p>
        </form>
      </div>
    </div>
  );
};

export default LoginPage;
