-- Tables owned by the NestJS API (not reachable through the REST resources:
-- they live outside the public schema and are never granted to API roles).

create table if not exists auth.refresh_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  family_id uuid not null,
  token_hash text not null unique,
  parent_id uuid,
  revoked_at timestamptz,
  expires_at timestamptz not null,
  user_agent text,
  ip text,
  created_at timestamptz not null default now()
);
create index if not exists refresh_tokens_user_idx on auth.refresh_tokens (user_id);
create index if not exists refresh_tokens_family_idx on auth.refresh_tokens (family_id);

-- Email confirmation and password recovery tokens (stored hashed).
create table if not exists auth.one_time_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  token_type text not null check (token_type in ('confirmation', 'recovery')),
  token_hash text not null unique,
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists one_time_tokens_user_idx on auth.one_time_tokens (user_id, token_type);

revoke all on auth.refresh_tokens, auth.one_time_tokens from anon, authenticated;
revoke all on auth.users from anon, authenticated;
