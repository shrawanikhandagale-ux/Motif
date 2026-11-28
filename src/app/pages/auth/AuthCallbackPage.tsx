import React, { useEffect, useState } from 'react';
import { Link, useNavigate, useSearchParams } from 'react-router-dom';
import { authService } from '../../../services/auth';
import { Button } from '../../../components/ui';

export const AuthCallbackPage: React.FC = () => {
  const [searchParams] = useSearchParams();
  const navigate = useNavigate();
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    (async () => {
      try {
        const errDesc = searchParams.get('error_description') ?? searchParams.get('error');
        if (errDesc) throw new Error(errDesc);

        const code = searchParams.get('code');
        const session = code ? await authService.exchangeCodeForSession(code) : await authService.getSession();
        if (!active) return;
        if (!session) {
          throw new Error('Verification link is invalid or has expired.');
        }
        const onboarded = Boolean(session.user.user_metadata?.onboarding_completed);
        navigate(onboarded ? '/home' : '/onboarding', { replace: true });
      } catch (err) {
        if (active) setError((err as Error).message);
      }
    })();
    return () => {
      active = false;
    };
  }, [searchParams, navigate]);

  return (
    <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)] p-4 sm:p-8 flex flex-col justify-center items-center font-sans">
      <div className="w-full max-w-md border-2 border-[var(--line)] bg-[var(--card-bg)] p-6 sm:p-8 shadow-hard space-y-4">
        {error ? (
          <>
            <h1 className="font-display font-extrabold text-xl tracking-tight text-[var(--ox)]">Verification Failed</h1>
            <p className="font-mono text-xs opacity-85">{error}</p>
            <Link to="/login">
              <Button variant="primary" size="md" className="w-full">
                Return to Sign In
              </Button>
            </Link>
          </>
        ) : (
          <p className="font-mono text-xs uppercase tracking-wider">Completing email verification...</p>
        )}
      </div>
    </div>
  );
};

export default AuthCallbackPage;
