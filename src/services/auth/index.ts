import type { AuthChangeEvent, Session, SupabaseClient, User } from '@supabase/supabase-js';
import { getSupabaseClient, isSupabaseConfigured } from '../../lib/supabase';

export interface DbProfile {
  id: string;
  full_name: string;
  handle: string;
  bio: string | null;
  avatar_url: string | null;
  website: string | null;
  is_public: boolean;
  created_at: string;
  updated_at: string;
}

const PROFILE_COLUMNS = 'id, full_name, handle, bio, avatar_url, website, is_public, created_at, updated_at';

export interface SignUpInput {
  email: string;
  password: string;
  fullName: string;
  handle?: string;
  redirectTo?: string;
}

export interface SignInInput {
  email: string;
  password: string;
}

export interface OnboardingPayload {
  fullName: string;
  handle: string;
  bio?: string;
  interests: string[];
  goals: string[];
  workspaceTypes: string[];
}

export const HANDLE_REGEX = /^[a-z0-9_]{3,30}$/;

export function normalizeHandle(raw: string): string {
  const cleaned = raw.toLowerCase().replace(/[^a-z0-9_]/g, '');
  if (cleaned.length >= 3) return cleaned.slice(0, 30);
  return cleaned.padEnd(3, 'x');
}

export function validatePasswordStrength(password: string): string | null {
  if (password.length < 10) return 'Password must be at least 10 characters.';
  if (!/[a-z]/.test(password) || !/[A-Z]/.test(password) || !/[0-9]/.test(password)) {
    return 'Password must include lowercase, uppercase, and numeric characters.';
  }
  return null;
}

export function createAuthService(clientProvider: () => SupabaseClient = getSupabaseClient) {
  return {
    isConfigured(): boolean {
      return isSupabaseConfigured;
    },

    async signUp(input: SignUpInput): Promise<{ user: User | null; session: Session | null; needsEmailVerification: boolean }> {
      const pwError = validatePasswordStrength(input.password);
      if (pwError) throw new Error(pwError);

      const sb = clientProvider();
      const email = input.email.trim().toLowerCase();
      const fullName = input.fullName.trim();
      const handle = input.handle ? normalizeHandle(input.handle) : undefined;
      const emailRedirectTo =
        input.redirectTo ?? (typeof window !== 'undefined' ? `${window.location.origin}/auth/callback` : undefined);

      const { data, error } = await sb.auth.signUp({
        email,
        password: input.password,
        options: {
          emailRedirectTo,
          data: {
            full_name: fullName,
            ...(handle ? { handle } : {}),
          },
        },
      });
      if (error) throw new Error(error.message);
      return {
        user: data.user,
        session: data.session,
        needsEmailVerification: Boolean(data.user && !data.session),
      };
    },

    async signIn(input: SignInInput): Promise<{ user: User; session: Session }> {
      const sb = clientProvider();
      const { data, error } = await sb.auth.signInWithPassword({
        email: input.email.trim().toLowerCase(),
        password: input.password,
      });
      if (error) throw new Error(error.message);
      if (!data.session || !data.user) {
        throw new Error('Authentication did not return an active session.');
      }
      return { user: data.user, session: data.session };
    },

    async signOut(): Promise<void> {
      const sb = clientProvider();
      const { error } = await sb.auth.signOut();
      if (error) throw new Error(error.message);
    },

    async resetPasswordForEmail(email: string, redirectTo?: string): Promise<void> {
      const sb = clientProvider();
      const target =
        redirectTo ?? (typeof window !== 'undefined' ? `${window.location.origin}/auth/update-password` : undefined);
      const { error } = await sb.auth.resetPasswordForEmail(email.trim().toLowerCase(), {
        redirectTo: target,
      });
      if (error) throw new Error(error.message);
    },

    async updatePassword(newPassword: string): Promise<User> {
      const pwError = validatePasswordStrength(newPassword);
      if (pwError) throw new Error(pwError);

      const sb = clientProvider();
      const { data, error } = await sb.auth.updateUser({ password: newPassword });
      if (error) throw new Error(error.message);
      if (!data.user) throw new Error('Unable to update password without an active recovery session.');
      return data.user;
    },

    async exchangeCodeForSession(code: string): Promise<Session> {
      const sb = clientProvider();
      const { data, error } = await sb.auth.exchangeCodeForSession(code);
      if (error) throw new Error(error.message);
      if (!data.session) throw new Error('Verification did not establish a session.');
      return data.session;
    },

    async getSession(): Promise<Session | null> {
      const sb = clientProvider();
      const { data, error } = await sb.auth.getSession();
      if (error) throw new Error(error.message);
      return data.session;
    },

    onAuthStateChange(callback: (event: AuthChangeEvent, session: Session | null) => void): () => void {
      const sb = clientProvider();
      const { data } = sb.auth.onAuthStateChange(callback);
      return () => data.subscription.unsubscribe();
    },

    async getProfile(userId: string): Promise<DbProfile | null> {
      const sb = clientProvider();
      const { data, error } = await sb
        .from('profiles')
        .select(PROFILE_COLUMNS)
        .eq('id', userId)
        .maybeSingle();
      if (error) throw new Error(error.message);
      return data as DbProfile | null;
    },

    async updateProfile(
      userId: string,
      patch: Partial<Pick<DbProfile, 'full_name' | 'handle' | 'bio' | 'avatar_url' | 'website' | 'is_public'>>,
    ): Promise<DbProfile> {
      const sb = clientProvider();
      const cleanPatch = { ...patch };
      if (typeof cleanPatch.handle === 'string') {
        cleanPatch.handle = normalizeHandle(cleanPatch.handle);
        if (!HANDLE_REGEX.test(cleanPatch.handle)) {
          throw new Error('Handle must be 3–30 lowercase letters, numbers, or underscores.');
        }
      }
      const { data, error } = await sb
        .from('profiles')
        .update(cleanPatch)
        .eq('id', userId)
        .select(PROFILE_COLUMNS)
        .single();
      if (error) throw new Error(error.message);
      return data as DbProfile;
    },

    async completeOnboarding(userId: string, payload: OnboardingPayload): Promise<DbProfile> {
      const sb = clientProvider();
      const updatedProfile = await this.updateProfile(userId, {
        full_name: payload.fullName.trim(),
        handle: normalizeHandle(payload.handle),
        bio: payload.bio?.trim() || null,
      });
      const { error: metaErr } = await sb.auth.updateUser({
        data: {
          full_name: updatedProfile.full_name,
          handle: updatedProfile.handle,
          onboarding_completed: true,
          interests: payload.interests,
          goals: payload.goals,
          workspace_types: payload.workspaceTypes,
        },
      });
      if (metaErr) throw new Error(metaErr.message);
      return updatedProfile;
    },
  };
}

export const authService = createAuthService();
