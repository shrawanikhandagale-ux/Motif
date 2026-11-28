// Live Supabase Auth + Profiles + Onboarding + RLS test suite for Batch 11 (Frontend Auth).
import { execSync } from 'node:child_process';
import { createServer } from 'vite';

const vite = await createServer({ server: { middlewareMode: true }, appType: 'custom', logLevel: 'silent' });
const { createTestSupabaseClient } = await vite.ssrLoadModule('/src/lib/supabase.ts');
const { createAuthService } = await vite.ssrLoadModule('/src/services/auth/index.ts');

const statusJson = JSON.parse(execSync('npx --yes supabase@latest status -o json').toString());
const API_URL = statusJson.API_URL;
const ANON_KEY = statusJson.ANON_KEY;
const SERVICE_KEY = statusJson.SERVICE_ROLE_KEY;

const assert = (c, m) => {
  if (!c) throw new Error('FAIL: ' + m);
};

// In-memory Storage implementation to verify session persistence across client reinstantiation
function createMemoryStorage() {
  const map = new Map();
  return {
    get length() { return map.size; },
    clear() { map.clear(); },
    getItem(k) { return map.has(k) ? map.get(k) : null; },
    key(i) { return Array.from(map.keys())[i] ?? null; },
    removeItem(k) { map.delete(k); },
    setItem(k, v) { map.set(k, String(v)); },
  };
}

const tag = Date.now();
const email1 = `b11_auth1_${tag}@test.dev`;
const email2 = `b11_auth2_${tag}@test.dev`;
let u1;
let u2;
let passed = false;

try {
  const storage1 = createMemoryStorage();
  let sb1 = createTestSupabaseClient(API_URL, ANON_KEY, storage1);
  let auth1 = createAuthService(() => sb1);

  // 1. Weak password rejected
  let weakRejected = false;
  try {
    await auth1.signUp({ email: email1, password: 'short', fullName: 'Weak' });
  } catch {
    weakRejected = true;
  }
  assert(weakRejected, 'weak password rejected');

  // 2. Email/password signup -> requires email verification when confirmations enabled
  const su = await auth1.signUp({
    email: email1,
    password: 'Password123!',
    fullName: 'B11 Creator',
    handle: `b11_${tag}`,
    redirectTo: 'http://localhost:5173/auth/callback',
  });
  assert(su.user?.id && su.needsEmailVerification === true, 'signup created user requiring email verification');
  u1 = su.user.id;

  // Confirm u1 email via admin API (simulating verification callback completion) + create u2
  await fetch(`${API_URL}/auth/v1/admin/users/${u1}`, {
    method: 'PUT',
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email_confirm: true }),
  });
  const u2Res = await fetch(`${API_URL}/auth/v1/admin/users`, {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: email2, password: 'Password123!', email_confirm: true, user_metadata: { full_name: 'B11 Two' } }),
  });
  u2 = (await u2Res.json()).id;

  // 3. Login + profile retrieval
  const si = await auth1.signIn({ email: email1, password: 'Password123!' });
  assert(si.session?.access_token && si.user.id === u1, 'signIn established session');
  const prof1 = await auth1.getProfile(u1);
  assert(prof1?.id === u1 && si.user.email === email1 && prof1.full_name === 'B11 Creator', 'handle_new_user created profile');

  // 4. Session restoration with fresh client reading same storage
  const sb1Restored = createTestSupabaseClient(API_URL, ANON_KEY, storage1);
  const auth1Restored = createAuthService(() => sb1Restored);
  const restoredSession = await auth1Restored.getSession();
  assert(restoredSession?.user?.id === u1, 'session restored from storage');

  // 5. Onboarding completion persists to public.profiles + user_metadata
  const onboarded = await auth1.completeOnboarding(u1, {
    fullName: 'B11 Updated',
    handle: `b11_upd_${tag}`,
    bio: 'Independent studio',
    interests: ['branding'],
    goals: ['Ship work'],
    workspaceTypes: ['studio'],
  });
  assert(onboarded.full_name === 'B11 Updated' && onboarded.bio === 'Independent studio', 'onboarding persisted profile');
  const afterMeta = await auth1.getSession();
  assert(afterMeta?.user?.user_metadata?.onboarding_completed === true, 'onboarding_completed persisted in metadata');

  // 6. RLS failure: u1 cannot update u2 profile
  let rlsBlocked = false;
  try {
    await auth1.updateProfile(u2, { full_name: 'Hacked' });
  } catch {
    rlsBlocked = true;
  }
  assert(rlsBlocked, 'cross-user profile update blocked by RLS');

  // 7. Password reset email + updatePassword + signOut
  await auth1.resetPasswordForEmail(email1, 'http://localhost:5173/auth/update-password');
  await auth1.updatePassword('NewPassword123!');
  await auth1.signOut();
  assert((await auth1.getSession()) === null, 'signOut cleared session');

  const reLogin = await auth1.signIn({ email: email1, password: 'NewPassword123!' });
  assert(reLogin.user.id === u1, 'login with updated password succeeded');

  console.log('BATCH 11 FRONTEND AUTH + RLS TESTS: ALL 7 ASSERTION GROUPS PASSED');
  passed = true;
} finally {
  try {
    for (const uid of [u1, u2]) {
      if (uid) {
        await fetch(`${API_URL}/auth/v1/admin/users/${uid}`, {
          method: 'DELETE',
          headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}` },
        });
      }
    }
  } catch {}
  try { await vite.close(); } catch {}
  if (!passed) process.exitCode = 1;
}
