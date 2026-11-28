import React, { useState } from 'react';
import { Link } from 'react-router-dom';
import { Button } from '../../../components/ui';
import { authService } from '../../../services/auth';

export const ForgotPasswordPage: React.FC = () => {
  const [email, setEmail] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [sent, setSent] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setSubmitting(true);
    try {
      await authService.resetPasswordForEmail(email);
      setSent(true);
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
            Password Reset
          </span>
        </div>

        <div className="border-2 border-[var(--line)] bg-[var(--card-bg)] p-6 sm:p-8 shadow-hard space-y-5">
          {sent ? (
            <div className="space-y-4">
              <h1 className="font-display font-extrabold text-2xl tracking-tight">Check your inbox.</h1>
              <p className="font-mono text-xs leading-relaxed opacity-85">
                If an account exists for <strong>{email}</strong>, a password recovery link has been sent.
              </p>
              <Link to="/login">
                <Button variant="primary" size="md" className="w-full">
                  Back to Sign In
                </Button>
              </Link>
            </div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4">
              <div>
                <h1 className="font-display font-extrabold text-2xl tracking-tight">Reset password.</h1>
                <p className="font-mono text-xs opacity-75 mt-1">Enter your email to receive a recovery link.</p>
              </div>
              {error && (
                <div role="alert" className="border-2 border-[var(--ox)] bg-[var(--card-subtle)] p-3 font-mono text-xs text-[var(--ox)]">
                  {error}
                </div>
              )}
              <div className="space-y-1.5">
                <label htmlFor="reset-email" className="block font-mono text-xs uppercase font-bold">
                  Email
                </label>
                <input
                  id="reset-email"
                  type="email"
                  required
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
                  placeholder="you@studio.design"
                />
              </div>
              <Button type="submit" variant="primary" size="md" className="w-full" disabled={submitting}>
                {submitting ? 'Sending Link...' : 'Send Reset Link'}
              </Button>
              <p className="font-mono text-xs text-center opacity-80 pt-2 border-t border-[var(--line)]">
                <Link to="/login" className="underline hover:text-[var(--ox)]">
                  Back to Sign In
                </Link>
              </p>
            </form>
          )}
        </div>
      </div>
    </div>
  );
};

export default ForgotPasswordPage;
