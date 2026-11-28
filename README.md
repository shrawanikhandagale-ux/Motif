# MOTIF

**MOTIF** is an independent creative studio operating system designed around a tactile, anti-corporate editorial aesthetic. It unifies skill acquisition, project authoring, multi-channel publishing & marketplace distribution, client/deliverable management, and outcome telemetry inside one multi-user workspace platform.

---

## Five Product Modules

1. **Learn (`src/modules/learn/`)** — Structured learning paths, lessons, practical studio briefs, skill trees, and curated creative resources (`paths`, `lessons`, `briefs`, `skills`, `resources`).
2. **Create (`src/modules/create/`)** — Brief-driven project authoring, checklist execution, versioned asset uploads, and studio-to-market asset handoffs (`projects`, `project_briefs`, `project_checklist_items`, `assets`).
3. **Market (`src/modules/market/`)** — Content drop planner, campaigns, social channel connections, marketplace listings, and buyer inquiry intake (`content_posts`, `campaigns`, `marketplace_listings`, `marketplace_inquiries`, `publishing_jobs`).
4. **Manage (`src/modules/manage/`)** — Client CRM, deliverable lifecycle (`Doing` -> `In Review` -> `Done`), versioned submissions, external `client_reviewer` feedback, and staff-only margin notes (`clients`, `deliverables`, `deliverable_submissions`, `deliverable_staff_notes`).
5. **Analyze (`src/modules/analyze/`)** — Studio telemetry, proven-skill tracking, and closed-loop learning insights (`workspace_telemetry_events`, `proven_skills`, `loopback_insights`, `activity_feed`).

---

## Implementation Status

| Layer | Current Status | Notes |
|---|---|---|
| **Frontend UI & Navigation** | Implemented | React 19 + TypeScript + Vite 8 + Tailwind CSS v4 across all 5 modules, Home, Landing, and Onboarding. |
| **PostgreSQL Schema & RLS** | Implemented & Pushed (Migrations `01–22`) | Deployed to hosted Supabase (`gpemimkbuyrdtkfktvzm`); verified locally across 12 SQL test suites. |
| **Supabase Edge Functions** | Implemented & Locally Verified | 10 Deno Edge Functions in `supabase/functions/`; **not yet deployed** to hosted Supabase. |
| **Offline Sync & Realtime Services** | Implemented & Locally Verified | `src/services/offline/` (IndexedDB + outbox) and `src/services/notifications/` (Realtime + RPCs); not yet wired to React UI. |
| **Frontend Auth & Route Guards** | Implemented | `src/lib/supabase.ts`, `src/services/auth/`, `AuthProvider`, `RequireAuth`, `/login`, `/signup`, `/forgot-password`, `/auth/callback`, `/auth/update-password`, and Supabase-persisted `/onboarding`. |
| **Frontend Modules (`Learn`–`Analyze`)** | Pending Live Wiring | Module services currently use `localStorage` (`progressStore`) and mock datasets pending live Supabase query wiring. |

---

## Tech Stack & Architecture

- **Frontend**: React 19, TypeScript, Vite 8, React Router 7, Tailwind CSS v4, Motion, Lucide React
- **Database & Auth**: Supabase PostgreSQL 17, Row-Level Security (`FORCE ROW LEVEL SECURITY`), `pgcrypto`, `pg_cron`, Supabase Auth, Supabase Storage, Supabase Realtime
- **Serverless / Workers**: Supabase Edge Functions (Deno)
- **External Services**: Stripe (Checkout & Webhooks), Resend (Invitation Email Outbox), Cloudflare Turnstile (Inquiry Spam Protection)

---

## Repository Structure

```text
MOTIF/
├── src/
│   ├── app/                    # App shell, routes, providers, Home/Landing/Onboarding pages
│   ├── components/             # Shared UI primitives and layout components
│   ├── modules/                # Feature modules: learn, create, market, manage, analyze, onboarding, home
│   ├── services/
│   │   ├── auth/               # Supabase Auth + profile & onboarding service
│   │   ├── notifications/      # NotificationService + Realtime WebSocket client
│   │   ├── offline/            # IndexedDB store + OfflineSyncEngine
│   │   └── storage/            # Current localStorage progressStore
│   ├── lib/
│   │   └── supabase.ts         # Singleton Supabase browser client (VITE_SUPABASE_URL/ANON_KEY)
│   └── types/                  # Shared TypeScript interfaces
├── supabase/
│   ├── config.toml             # Local Supabase & Edge Function verify_jwt configuration
│   ├── migrations/             # 22 sequential SQL migrations (01–22)
│   ├── functions/              # 10 Edge Functions + _shared utilities
│   ├── tests/                  # 12 SQL test suites + 9 Edge/client test suites
│   └── seed.sql                # Local development seed data
├── .env.example                # Environment variable placeholders (no secrets)
└── package.json
```

---

## Local Setup & Environment Variables

### Prerequisites
- Node.js 20+ (tested on Node 24)
- Docker Desktop (for local Supabase stack)
- Supabase CLI (`npx supabase@latest`)

### 1. Install dependencies & build frontend
```bash
npm install
npm run build
```

### 2. Configure environment variables
Copy `.env.example` to `.env` (never commit `.env` or `.env.local`):

- **Frontend (`VITE_` — public)**: `VITE_SUPABASE_URL`, `VITE_SUPABASE_ANON_KEY`, `VITE_TURNSTILE_SITE_KEY`
- **Edge Functions (server-side secrets only)**: `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `RESEND_API_KEY`, `TURNSTILE_SECRET_KEY`, `WORKER_SECRET`, `TOKEN_ENCRYPTION_KEY`, `ALLOWED_ORIGIN` (plus optional `RESEND_FROM_EMAIL`, `TURNSTILE_EXPECTED_HOSTNAME`)

### 3. Local Supabase & Migrations (`01–22`)
```bash
npx supabase start
npx supabase db reset
```

`db reset` applies all 22 migrations (`20261121000001_foundation.sql` through `20261128000022_notifications_and_realtime.sql`) and `supabase/seed.sql`.

---

## Security Architecture

- **Tenant & User Isolation**: All tenant- and user-owned `public` tables enforce `ENABLE ROW LEVEL SECURITY` and `FORCE ROW LEVEL SECURITY`.
- **Privilege Hardening**: `SECURITY DEFINER` functions pin `search_path = ''`; internal helpers live in the non-exposed `private` schema; worker/admin RPCs are restricted to `service_role`.
- **Storage Privacy**: `studio-assets` is private (`public = false`); direct authenticated `INSERT` into `public.assets` is revoked in favor of atomic `reserve_asset_upload()` + `commit_asset_upload()` quota checks; external reviewers download via short-lived (`120s`) signed URLs.
- **Collaboration & Staff Notes**: `deliverable_staff_notes` is isolated to workspace staff (`owner`, `admin`, `member`) and excluded from reviewer APIs, data exports, and notifications.
- **Billing & Webhooks**: `stripe-webhook` verifies HMAC-SHA256 signatures with a 300s replay window, uses atomic `billing_webhook_events` claim/idempotency, enforces out-of-order protection, and applies a 7-day `past_due` grace period.
- **Privacy & Deletion**: `account-delete` requires password reauthentication, blocks sole-owner studio deletion (`409`), preserves continuing studio resources via `ON DELETE SET NULL`, enqueues durable external cleanup jobs, and retains immutable `privacy_audit_logs`.

---

## Testing & Verification

Local verification suites under `supabase/tests/`:
- **12 SQL suites** (`rls_smoke.sql` + `batch1_security.sql` through `batch10_cross_batch_integration.sql`) executed against local Postgres via `psql -v ON_ERROR_STOP=1`.
- **9 Edge Function & client suites** (`batch1_1_edge_inquiry_test.mjs` through `batch10_stripe_blocker_test.mjs`) executed against local `supabase functions serve` and mocked external APIs (Stripe, Resend, Turnstile).
- **Frontend build**: `npm run build` (`tsc -b && vite build`).

### Deployment Notes (Hosted Supabase)
1. Link the project (`npx supabase link --project-ref <project-ref>`) and push migrations (`npx supabase db push`).
2. Provision production secrets via `npx supabase secrets set`.
3. Deploy all 10 Edge Functions (preserving `--no-verify-jwt` for `stripe-webhook`, `cleanup-worker`, `publish-worker`, `send-workspace-invitation`, and `submit-inquiry` per `supabase/config.toml`).
4. Configure external schedulers to invoke `cleanup-worker` and `publish-worker` with `x-worker-secret`.

---

## Roadmap, Contributing & License

- **Next Phase**: Deploy Edge Functions & secrets to hosted Supabase, then wire `OfflineSyncEngine`, `NotificationService`, and the 5 frontend modules to live Supabase APIs.
- **Contributing**: Branch from `main`, keep migrations additive, never commit `.env` files or secrets, and ensure all SQL, Edge/client, and build checks pass before opening a PR.
- **License**: Proprietary / Private repository (`private: true` in `package.json`; no open-source `LICENSE` file is currently defined).
