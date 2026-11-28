import React, { useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { Button } from '../../../components/ui';
import { authService } from '../../../services/auth';

export const UpdatePasswordPage: React.FC = () => {
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const navigate = useNavigate();

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    if (password !== confirmPassword) {
      setError('Passwords do not match.');
      return;
    }
    setSubmitting(true);
    try {
      await authService.updatePassword(password);
      navigate('/home', { replace: true });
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
            Update Password
          </span>
        </div>

        <form onSubmit={handleSubmit} className="border-2 border-[var(--line)] bg-[var(--card-bg)] p-6 sm:p-8 shadow-hard space-y-4">
          <div>
            <h1 className="font-display font-extrabold text-2xl tracking-tight">Set new password.</h1>
            <p className="font-mono text-xs opacity-75 mt-1">Choose a strong password (10+ chars, upper, lower, digit).</p>
          </div>
          {error && (
            <div role="alert" className="border-2 border-[var(--ox)] bg-[var(--card-subtle)] p-3 font-mono text-xs text-[var(--ox)]">
              {error}
            </div>
          )}
          <div className="space-y-1.5">
            <label htmlFor="new-password" className="block font-mono text-xs uppercase font-bold">
              New Password
            </label>
            <input
              id="new-password"
              type="password"
              required
              minLength={10}
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
            />
          </div>
          <div className="space-y-1.5">
            <label htmlFor="confirm-password" className="block font-mono text-xs uppercase font-bold">
              Confirm Password
            </label>
            <input
              id="confirm-password"
              type="password"
              required
              minLength={10}
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
              className="w-full px-3 py-2 border-2 border-[var(--line)] bg-[var(--bg)] text-[var(--ink)] font-mono text-sm focus:outline-2 focus:outline-[var(--ox)]"
            />
          </div>
          <Button type="submit" variant="primary" size="md" className="w-full" disabled={submitting}>
            {submitting ? 'Updating...' : 'Update Password'}
          </Button>
        </form>
      </div>
    </div>
  );
};

export default UpdatePasswordPage;
