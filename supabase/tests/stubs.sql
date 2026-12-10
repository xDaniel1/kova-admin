-- Minimal stand-ins for what a Supabase project provides, so the migrations can run on a plain local
-- Postgres (15+): the API roles, auth.uid()/role()/jwt() driven by request.jwt.claims, auth.users and
-- friends, storage tables, pg_net, Vault, pg_cron and the Realtime publication. Shapes follow Supabase
-- closely enough for the Tower migrations; nothing here is used outside supabase/tests/.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create role supabase_admin nologin;
grant anon, authenticated, service_role to current_user;

create schema auth;
create schema storage;
create schema extensions;
create schema net;
create schema vault;
create schema cron;
grant usage on schema public, auth, storage to anon, authenticated, service_role;

create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
create function auth.uid() returns uuid language sql stable as $$ select nullif(auth.jwt() ->> 'sub', '')::uuid $$;
create function auth.role() returns text language sql stable as $$ select auth.jwt() ->> 'role' $$;
grant execute on function auth.jwt(), auth.uid(), auth.role() to anon, authenticated, service_role;

create table auth.users (
    id uuid primary key default gen_random_uuid(),
    email varchar(255), phone text,
    created_at timestamptz default now(), updated_at timestamptz default now(),
    last_sign_in_at timestamptz, banned_until timestamptz, email_confirmed_at timestamptz,
    raw_user_meta_data jsonb default '{}', raw_app_meta_data jsonb default '{}'
);
-- aal and factor_id as Supabase Auth keeps them (aal is the enum auth.aal_level there; text compares the same).
create table auth.sessions (id uuid primary key default gen_random_uuid(), user_id uuid references auth.users (id) on delete cascade,
                            aal text default 'aal1', factor_id uuid);
-- Real Supabase types factor_type/status as enums (auth.factor_type, auth.factor_status); text compares the same.
create table auth.mfa_factors (id uuid primary key default gen_random_uuid(), user_id uuid not null references auth.users (id) on delete cascade,
                               friendly_name text, factor_type text not null default 'totp', status text not null default 'unverified',
                               created_at timestamptz default now(), updated_at timestamptz default now());
create table auth.identities (id uuid primary key default gen_random_uuid(), user_id uuid references auth.users (id) on delete cascade,
                              provider text, created_at timestamptz default now(), last_sign_in_at timestamptz);

create table storage.buckets (id text primary key, name text, public boolean default false, file_size_limit bigint, allowed_mime_types text[]);
create table storage.objects (
    id uuid primary key default gen_random_uuid(), bucket_id text references storage.buckets (id), name text,
    owner uuid, owner_id text, created_at timestamptz default now(), metadata jsonb, user_metadata jsonb, unique (bucket_id, name)
);
alter table storage.objects enable row level security;
grant select, insert, update, delete on storage.objects to anon, authenticated, service_role;
grant select on storage.buckets to anon, authenticated, service_role;

create table net.calls (id bigserial primary key, url text, body jsonb, headers jsonb, at timestamptz default now());
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}', headers jsonb default '{}', timeout_milliseconds integer default 5000)
returns bigint language sql as $$ insert into net.calls (url, body, headers) values (url, body, headers) returning id $$;
-- pg_net's response table (a request's id is its net.calls id here). Tests insert the responses themselves.
create table net._http_response (id bigint, status_code integer, content_type text, headers jsonb, content text, timed_out boolean, error_msg text, created timestamptz not null default now());

create table vault.secrets (id uuid primary key default gen_random_uuid(), name text unique, secret text);
create view vault.decrypted_secrets as select id, name, secret as decrypted_secret from vault.secrets;
-- Supabase Vault 0.3's signature (four arguments, three with defaults), so a lookup by exact two-text signature fails here too.
create function vault.create_secret(new_secret text, new_name text default null, new_description text default '', new_key_id uuid default null) returns uuid language sql
as $$ insert into vault.secrets (name, secret) values (new_name, new_secret) returning id $$;

create table cron.job (jobid bigserial primary key, jobname text unique, schedule text, command text);
create table cron.job_run_details (runid bigserial primary key, jobid bigint, command text);
create function cron.schedule(job_name text, schedule text, command text) returns bigint language sql
as $$ insert into cron.job (jobname, schedule, command) values (job_name, schedule, command)
      on conflict (jobname) do update set schedule = excluded.schedule, command = excluded.command returning jobid $$;
create function cron.unschedule(job_name text) returns boolean language sql
as $$ with d as (delete from cron.job where jobname = job_name returning 1) select exists (select 1 from d) $$;
-- pg_cron's other overload, for a job scheduled without a name.
create function cron.unschedule(job_id bigint) returns boolean language sql
as $$ with d as (delete from cron.job where jobid = job_id returning 1) select exists (select 1 from d) $$;

create publication supabase_realtime;

-- Supabase's defaults: everything new in public is granted to the API roles.
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
