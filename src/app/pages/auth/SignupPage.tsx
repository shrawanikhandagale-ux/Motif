import React, { useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { Button } from '../../../components/ui';
import { authService, normalizeHandle } from '../../../services/auth';
import { isSupabaseConfigured } from '../../../lib/supabase';

export const SignupPage: React.FC = () => {
  const [fullName, setFullName] = useState('');
  const [handle, setHandle] = useState('');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [verificationSent, setVerificationSent] = useState(false);
  const navigate = useNavigate();

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (!isSupabaseConfigured) {
      setError('Supabase authentication is not configured in this environment.');
      return;
    }
    setSubmitting(true);
    try {
      const res = await authService.signUp({
        email,
        password,
        fullName,
        handle: handle ? normalizeHandle(handle) : undefined,
      });
      if (res.needsEmailVerification) {
        setVerificationSent(true);
      } else {
        navigate('/onboarding', { replace: true });
      }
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
            Create Account
          </span>
        </div>

        <div className="border-2 border-[var(--line)] bg-[var(--card-bg)] p-6 sm:p-8 shadow-hard space-y-5">
          {verificationSent ? (
            <div className="space-y-4">
              <h1 className="font-display font-extrabold text-2xl tracking-tight">Verify your email.</h1>
              <p className="font-mono text-xs leading-relaxed opacity-85">
                We sent a verification link to <strong>{email}</strong>. Open the link to activate your studio account.
              </p>
              <Link to="/login">
                <Button variant="primary" size="md" className="w-full">
                  Return to Sign In
                </Button>
              </Link>
            </div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4">
              <div>
                <h1 className="font-display font-extrabold text-2xl tracking-tight">Join MOTIF.</h1>
                <p className="font-mono text-xs opacity-75 mt-1">Create your independent studio account.</p>
              </div>

              {error && (
                <div role="alert" className="border-2 border-[var(--ox)] bg-[var(--card-subtle)] p-3 font-mono text-xs text-[var(--ox)]">
                  {error}
                </div>
              )}

              <div className="space-y-1.5">
                <label htmlFor="signup-name" className="block font-mono text-xs uppercase font-bold">
                  Full Name
                </label>
                <input
                  id="signup-name"
                  type="text"
                  required
                  value={fullName}
                  onChange={(e) => setFullName(e.target.value)}
                  className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
                  placeholder="Ada Lovelace"
                />
              </div>

              <div className="space-y-1.5">
                <label htmlFor="signup-handle" className="block font-mono text-xs uppercase font-bold">
                  Studio Handle
                </label>
                <input
                  id="signup-handle"
                  type="text"
                  value={handle}
                  onChange={(e) => setHandle(e.target.value)}
                  className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
                  placeholder="ada_studio"
                />
              </div>

              <div className="space-y-1.5">
                <label htmlFor="signup-email" className="block font-mono text-xs uppercase font-bold">
                  Email
                </label>
                <input
                  id="signup-email"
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
                <label htmlFor="signup-password" className="block font-mono text-xs uppercase font-bold">
                  Password (10+ chars, upper, lower, digit)
                </label>
                <input
                  id="signup-password"
                  type="password"
                  required
                  minLength={10}
                  autoComplete="new-password"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
                  placeholder="••••••••••"
                />
              </div>

              <Button type="submit" variant="primary" size="md" className="w-full" disabled={submitting}>
                {submitting ? 'Creating Account...' : 'Create Account'}
              </Button>

              <p className="font-mono text-xs text-center opacity-80 pt-2 border-t border-[var(--line)]">
                Already have an account?{' '}
                <Link to="/login" className="font-bold underline hover:text-[var(--ox)]">
                  Sign in
                </Link>
              </p>
            </form>
          )}
        </div>
      </div>
    </div>
  );
};

export default SignupPage;
