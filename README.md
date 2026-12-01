# DITS Security API (NestJS)

The standalone backend for the DITS Security web app, which lives in the sibling repo `../dits-read-only-security`.

A standalone Node.js / NestJS backend for the DITS Security platform. It covers everything the web app does through Supabase today: sign-up and sign-in, CRUD for every table, every business operation, file storage, live updates and the scheduled background jobs.

- **156 resources** (tables and views) with full CRUD, filtering, sorting, paging, search, embedded relations, bulk writes, upserts, soft delete and restore
- **130+ business operations**, such as dispatching incidents, publishing shifts, generating payroll and invoices, moving candidates through the pipeline, grading assessments and running analytics
- **Auth**: sign-up (creates the workspace), login, refresh-token rotation with reuse detection, logout, password change and reset, email confirmation, sessions, and admin-created employee logins
- **Storage**: 11 buckets with the same per-company folder rules, signed URLs, and size and type limits
- **Realtime**: Server-Sent Events for notifications, incidents, dispatches, site visits and alerts
- **Jobs**: the 12 scheduled jobs (SLA, patrols, fleet, facility, invoicing, learning rules, recruitment, data retention)
- **Swagger UI** at `/docs` (1100+ endpoints, OpenAPI JSON at `/docs/openapi.json`). The full list is in [docs/API_CATALOG.md](docs/API_CATALOG.md).

### Testing the API in Swagger

1. Open `http://localhost:3000/docs`. The default page, **All APIs — by module**, has one section per module (core, settings, notifications, workforce, operations, invoicing, recruitment, learning, assessments), after the platform sections (auth, admin, storage, …). For a single module broken down per resource, pick it from **Select a definition** at the top right.
2. Open `auth` → `POST /auth/login` (or `/auth/signup`) and click **Execute**. The returned token is applied automatically, so you don't need to click Authorize. It stays applied when you switch modules and across page reloads.
3. Switch to a module. Its first section, **actions**, holds the business operations. After that comes one section per resource (`clients`, `sites`, `incidents`…). Use the filter box to jump to one.

Each module's spec is also available on its own at `/docs/{module}.json` (e.g. `/docs/operations.json`, `/docs/platform.json`), for Postman or code generators. `/docs/openapi.json` is the full spec.
4. Endpoints marked with the service-key lock (`/jobs`, `/schema/reload`) need **Authorize → service-key** with your `SERVICE_API_KEY`.

## How it works

```
 client ──HTTP──▶ NestJS API ──(one transaction per request, as the caller)──▶ PostgreSQL
                    │  auth (JWT + refresh tokens)                               ├─ app schema = db/app-migrations
                    │  /{module}/{resource}   CRUD                                 │  (tables, RLS policies, triggers,
                    │  /{module}/rpc/{fn}     business operations                  │   business functions)
                    │  /storage  /realtime  /jobs  /schema                         └─ platform layer (db/bootstrap)
```

The application's rules live in the database: about 20,000 lines of SQL covering row-level security per company and role, validation triggers, numbering, audit logs and business functions. Rewriting all of that in TypeScript would duplicate it and risk drift. The API runs that SQL as it is:

1. **One schema.** On start, the API applies `db/app-migrations` to a plain PostgreSQL database. These are copies of the frontend repo's `supabase/migrations`, the same files the Supabase project uses. Before them it applies a small platform layer (`db/bootstrap/000_platform_compat.sql`), which provides what Supabase used to: the `anon`, `authenticated` and `service_role` roles, `auth.users`, `auth.uid()`, the `storage` tables and a `pg_cron`-compatible job table. The API's own tables come after, from `db/migrations/`.
2. **Every request runs as the caller.** The API verifies the access token, opens a transaction, switches to role `authenticated` and sets the caller's JWT claims, the same way PostgREST does. Company isolation, role permissions, triggers and security-definer functions then work exactly as they did on Supabase.
3. **The endpoints come from the live schema.** Resources and functions are read from the database catalogue at startup. Every identifier in a request is checked against that catalogue, and every value is sent as a bind parameter. A new migration adds its endpoints automatically.

## Quick start (no Docker)

```bash
cd dits-read-only-security-backend
npm install
cp .env.example .env            # then set JWT_SECRET (and SERVICE_API_KEY if you need server-to-server access)
npm run db:local                # terminal 1: local PostgreSQL 17 on :54329 (embedded, no install needed)
npm run start:dev               # terminal 2: applies migrations, then serves http://localhost:3000
```

- API: `http://localhost:3000/api/v1`
- Docs: `http://localhost:3000/docs` (OpenAPI JSON: `/docs/openapi.json`)
- Demo data: `npm run db:seed`, which loads `db/seed.sql`

With Docker: `JWT_SECRET=$(openssl rand -base64 48) docker compose up --build`.

## Using the API

### Auth

```http
POST /api/v1/auth/signup   { "email", "password", "full_name", "company_name" }   → { user, session }
POST /api/v1/auth/login    { "email", "password" }                                → { access_token, refresh_token, expires_in, user }
POST /api/v1/auth/refresh  { "refresh_token" }                                    → new session (the old refresh token stops working)
GET  /api/v1/auth/me                                                              → user, profile, permissions, companies
```

Send `Authorization: Bearer <access_token>` on every other call. Other endpoints: `logout`, `change-password`, `forgot-password`, `reset-password`, `verify-email`, `resend-confirmation`, `sessions`, and `PATCH /auth/me`. Passwords are stored as bcrypt hashes, the same format Supabase uses, so imported users keep their passwords.

### Resources: `/{module}/{resource}`

Modules: `core`, `settings`, `notifications`, `workforce`, `operations`, `invoicing`, `recruitment`, `learning`, `assessments`.

| Call | Meaning |
| --- | --- |
| `GET /operations/sites` | list (`{ data, meta: { total, limit, offset, page, pageSize } }`) |
| `GET /operations/sites/{id}` | one row (404 if missing or not visible to you) |
| `POST /operations/sites` | create; send an array to create many |
| `PATCH /operations/sites/{id}` | update (`PUT` does the same) |
| `DELETE /operations/sites/{id}` | archive when the table has `deleted_at`, otherwise delete; `?hard=true` always deletes |
| `POST /operations/sites/{id}/restore` | un-archive |
| `PATCH` / `DELETE /operations/sites?status=eq.inactive` | bulk; at least one filter required |

Query language, compatible with what the frontend already sends to Supabase:

```
?select=id,name,client:clients(id,name),site_contacts(name)   columns + embedded relations (FK-based, nested)
?status=eq.active&created_at=gte.2026-01-01&id=in.(a,b)&deleted_at=is.null
?name=ilike.*gate*            ?status=not.in.(closed,cancelled)       ?tags=cs.{vip}
?or=(priority.gte.3,status.eq.escalated)
?order=created_at.desc,name.asc.nullslast
?limit=50&offset=100   or   ?page=3&pageSize=25          ?search=globex   ?includeDeleted=true   ?count=none
POST ...?upsert=true&onConflict=tenant_id,code           POST ...?ignoreDuplicates=true
```

You don't need to send `tenant_id`: it defaults to the caller's current company, and row-level security rejects any other company.

### Business operations: `/{module}/rpc/{function}`

```http
POST /api/v1/operations/rpc/dispatch_incident     { "p_incident": "…", "p_officer": "…", "p_instructions": "Check gate 3" }
POST /api/v1/invoicing/rpc/invoicing_generate     { "p_contract": "…", "p_from": "2026-11-01", "p_to": "2026-11-30" }
GET  /api/v1/operations/rpc/analytics_incidents?p_from=2026-11-01&p_to=2026-11-30
```

Arguments are the function's named parameters. `GET` works only for read-only functions. The response is the function's result as JSON. Each function's signature is listed in `/docs` and at `GET /schema/functions/{name}`.

### Files: `/storage`

```http
POST   /api/v1/storage/{bucket}/upload          multipart: file, path="{tenant_id}/…", upsert?
GET    /api/v1/storage/{bucket}/object/{path}   download (if the bucket's policy lets you read it)
POST   /api/v1/storage/{bucket}/sign            { path | paths, expiresIn? } → signedUrl (works without a token)
GET    /api/v1/storage/{bucket}/list?prefix=…
POST   /api/v1/storage/{bucket}/move            { from, to }
DELETE /api/v1/storage/{bucket}                 { paths: [...] }
```

Buckets: `site-documents`, `employee-documents`, `incident-attachments`, `vehicle-documents`, `vendor-documents`, `work-order-attachments`, `company-assets`, `patrol-evidence`, `learning-content`, `assessment-uploads`, `recruitment-files`. Files are stored under `STORAGE_DIR`.

### Live updates: `/realtime/stream`

```js
const es = new EventSource(`${API}/realtime/stream?access_token=${token}&tables=notifications,incident_dispatches`);
es.addEventListener('change', (e) => { const { table, event, id } = JSON.parse(e.data); /* re-fetch through the REST API */ });
```

Events carry only ids, so clients re-read the rows they need, and row-level security still applies. Notifications reach only their recipient. Other tables reach users of the same company.

### Server-to-server

When `SERVICE_API_KEY` is set (at least 32 characters), sending `X-Service-Key: <key>` runs a request as `service_role`, which bypasses row-level security. Keep the key server-side. It also unlocks `GET /jobs`, `POST /jobs/{name}/run` and `POST /schema/reload`.

### Errors

Every error has the same shape: `{ statusCode, error, message, code?, details?, hint? }`. Database errors keep their SQLSTATE in `code`. Messages raised by the database functions are passed through as written. Status codes:

| Status | Meaning |
| --- | --- |
| 400 | invalid input, check constraint, or a function's own validation |
| 401 | not signed in |
| 403 | not permitted (row-level security or permissions) |
| 404 | unknown, or not visible to you |
| 409 | duplicate, linked record, or overlap |
| 422 | roster rule warning (`code: RS001`): save again with a reason |

## Background jobs

The migrations register their jobs with `cron.schedule(...)` just as they did on Supabase. The API's scheduler reads `cron.job` every minute (UTC) and runs the jobs that are due. Each job takes a Postgres advisory lock, so with several API instances it still runs only once. Run history is kept in `cron.job_run_details`. To disable the scheduler on an instance, set `SCHEDULER_ENABLED=false`.

## Project layout

```
dits-read-only-security-backend/
  db/app-migrations/   application schema (copied from the frontend repo's supabase/migrations)
  db/seed.sql          demo data (copied from the frontend repo)
  db/bootstrap/        platform layer (roles, auth, storage, cron) – idempotent, applied on every start
  db/migrations/       the API's own tables (refresh tokens, one-time tokens, realtime triggers)
  scripts/             generate-registry.mjs (module map), api-catalog.mjs (docs/API_CATALOG.md)
  src/
    auth/              signup/login/refresh/… + JWT/refresh-token service
    admin/             employee logins (port of the create-employee-login edge function), suspend/reactivate
    resources/         generic CRUD controller/service
    rpc/               business operations
    query/             query-string parser + SQL builder (PostgREST-compatible subset)
    database/          pool + per-request role switching, migrator, schema introspection
    storage/ realtime/ scheduler/ meta/ health/ mail/ docs/ registry/ common/ config/ cli/
  test/                end-to-end tests (embedded PostgreSQL)
```

## Commands

| Command | Purpose |
| --- | --- |
| `npm run start:dev` | watch mode |
| `npm run build` / `npm run start:prod` | compile to `dist/` and run |
| `npm run db:local` | embedded PostgreSQL 17 on :54329 (`-- --reset` wipes it) |
| `npm run db:migrate` / `db:status` / `db:seed` | migrations without starting the API |
| `npm test` | unit tests (query parser/builder, scheduler, migrator) |
| `npm run test:e2e` | full end-to-end suite against a throwaway database |
| `npm run sync:migrations` | copy new migrations (and the seed) from `../dits-read-only-security`, or from a path you pass, then rebuild the module map |
| `npm run registry:generate` | rebuild the resource and function → module map after adding migrations |
| `npm run docs:catalog -- <openapi url>` | regenerate `docs/API_CATALOG.md` |

## Moving data off Supabase

1. Point `DATABASE_URL` at the new database and start the API once, which creates the schema.
2. Copy the data. Dump `public` with `pg_dump --data-only --schema=public` from the Supabase project. Copy `auth.users` with `id, email, encrypted_password, email_confirmed_at, raw_user_meta_data, raw_app_meta_data, created_at`. Disable triggers while loading (`session_replication_role = replica`) so the sign-up provisioning triggers don't run again.
3. Copy the storage files into `STORAGE_DIR/{bucket}/{path}`, and the `storage.objects` rows (`bucket_id, name, owner, metadata`).
4. Users keep their passwords (bcrypt). Their old Supabase sessions end, so they sign in once.

## Production notes

- The database user must be able to create roles, or the roles `anon`, `authenticated` and `service_role` must already exist and be granted to it. On managed PostgreSQL, run `db/bootstrap/000_platform_compat.sql` once as an admin.
- Set `NODE_ENV=production` (turns off Swagger unless `SWAGGER_ENABLED=true`), a strong `JWT_SECRET`, `CORS_ORIGINS`, `PUBLIC_URL` and `SMTP_URL`. Set `TRUST_PROXY=true` behind a load balancer.
- `STORAGE_DIR` must be persistent and shared by all instances (a volume or network file system).
- Schema changes still go in the frontend repo's `supabase/migrations`, which the Lovable project owns. Bring them over with `npm run sync:migrations`. The API applies new files when it starts and refuses to start if one fails. Migrations that only this API needs go in `db/migrations/`.
