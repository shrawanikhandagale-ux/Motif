// Per-channel provider adapters. These are INTENTIONALLY stubs: each needs the provider's app
// credentials and API contract (Meta Graph API, LinkedIn Posts API, YouTube Data API, ...).
// Until implemented they throw, which the queue turns into the documented retry/backoff + failure notification.
import type { Tokens } from "../_shared/tokens.ts";
export type { Tokens };
export type Post = { id: string; title: string; caption: string | null; channel: string };

export interface Adapter {
  /** Exchange the refresh token; return the NEW access + refresh tokens (the old refresh token is dead upstream). */
  refresh(refreshToken: string): Promise<Tokens>;
  /** Publish the post. Throw on any failure. */
  publish(tokens: Tokens, post: Post): Promise<void>;
}

const notImplemented = (channel: string): Adapter => ({
  refresh: () => Promise.reject(new Error(`${channel}: token refresh adapter not implemented`)),
  publish: () => Promise.reject(new Error(`${channel}: publish adapter not implemented`)),
});

export const adapters: Record<string, Adapter> = {
  Instagram: notImplemented("Instagram"),
  Pinterest: notImplemented("Pinterest"),
  LinkedIn: notImplemented("LinkedIn"),
  YouTube: notImplemented("YouTube"),
  Newsletter: notImplemented("Newsletter"),
  Website: notImplemented("Website"),
};
