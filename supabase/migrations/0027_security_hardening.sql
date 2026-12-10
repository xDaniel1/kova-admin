-- Migration 0027: security hardening (December 2026 review).
--
-- What changes, and the client contract that goes with it, is written up in docs/security-migration.md.
-- In short:
--   1. Traffic reports: public.traffic_reports becomes an owner-run, security-barrier view over
--      kova_private.traffic_reports. Browser roles lose every privilege on the base table and on the
--      kova_private schema. Inserts and deletes go through SECURITY DEFINER INSTEAD OF triggers that check
--      auth.uid() themselves: id and created_at are server-made, blocked reporters and anyone over 10
--      reports an hour (3 in an account's first day) are refused, and only the reporter or an editor may delete. Other people's reports
--      are visible for two hours (what every app already asks for) and never once hidden by flags.
--   2. Flags: one per hour cap (10), accounts at least a day old, never your own report, blocked accounts
--      cannot flag. Three distinct flags HIDE a report (no automatic delete); an editor confirms or
--      restores it in Tower (admin_resolve_flagged_report). A hidden report deleted before that (its author's
--      account going) leaves an anonymous record in kova_private.held_reports; the queue pages oldest first.
--   3. A shared rate limiter (kova_private.rate_hits / kova_private.take) keyed by the signed-in user or a
--      salted hash of the caller's IP, with global daily ceilings (separate for signed-in and signed-out
--      callers), on feedback, client_errors,
--      report_client, report_coverage, reports, flags and screenshot uploads.
--   4. client_errors inserts are bounded (lengths, app, user_id).
--   5. feedback-screenshots: only '<feedback uuid>.jpg' names, 5 MB JPEG, bound to the feedback row (stored,
--      and uploaded by the same account, read from Storage's owner or owner_id), policy helpers in kova_policy
--      (not exposed as RPCs), feedback deleted only through admin_delete_feedback,
--      deletable only once no feedback row points at them, orphans listed for the daily cleanup.
--   6. Push: one notification per event type per minute (the rest are counted into the next one), generic
--      text, devices tied to admin_users (cascade) and to known push-service hosts.
--   7. Roles: admin_log is internal, signing users out is owner-only, actions on another admin are
--      owner-only, new admins default to viewer, refreshing the county cache needs write access, and
--      viewers see neither synced places nor e-mail addresses or phone numbers (masked in every admin_*
--      read; feedback.contact only through admin_feedback_contacts()).
--   8. Optional MFA: with kova_private.settings require_admin_mfa = 'true' every role helper needs an aal2
--      session on an account whose authenticators an owner approved. Off by default; owners turn it on from
--      Tower (admin_set_require_mfa) once every admin has enrolled and each approval made while it was
--      optional is confirmed by name; later authenticators wait for an owner.
--   9. Execute privileges: nothing in public, kova_private or kova_policy is executable by anon/authenticated
--      unless listed in section 9 (admin_* functions only if they call a role check); new functions no longer get PUBLIC/anon/authenticated execute by default.
--      anon reads only app_config (key, value).
--  10. speed_limits_in_box / cameras_in_box refuse boxes over 0.6° a side or non-finite corners,
--      sync_snapshots are size-capped and follow the shared newest-wins contract (database-issued version,
--      40001 on a stale write, 23514 with server_time= on a clock ahead), search_path is pinned, and
--      report_client never rebinds an install that belongs to another account.
--  11. The digest cron job reads its secret from Vault at run time instead of carrying it in cron.job.
--      Each run is recorded for Tower's Recent sends (kova_private.digest_runs, settled every 10 minutes);
--      a secret left in kova_private.settings is moved into Vault and the plaintext copy deleted.
--
-- Schema drift: traffic_report_flags, blocked_reporters and is_blocked_reporter come from the iOS repo's
-- schema.sql, enforcement_cameras from its supabase/imports, client_errors from kova-web. Everything that
-- touches them checks they exist (or creates them in their documented shape) first.
--
-- Apply after 0026, as the database owner, AFTER Tower is deployed from a build that includes this branch
-- (older Tower builds read feedback with select=*, which the contact column grant refuses).
-- Rerunnable. Functional rollback: supabase/rollback/0027_security_hardening_rollback.sql.
begin;

-- ===========================================================================================
-- 0. Private settings, MFA gate and role helpers
-- ===========================================================================================
create schema if not exists kova_private;
create table if not exists kova_private.settings (key text primary key, value text not null);
revoke all on kova_private.settings from public, anon, authenticated;
insert into kova_private.settings (key, value) values ('require_admin_mfa', 'false') on conflict (key) do nothing;
-- Salt for hashed IP rate-limit keys (never leaves the database).
insert into kova_private.settings (key, value)
values ('rate_salt', md5(random()::text || clock_timestamp()::text) || md5(gen_random_uuid()::text))
on conflict (key) do nothing;

-- The caller's JWT claims (Supabase's auth.jwt() when present, else the raw GUC).
create or replace function kova_private.jwt_claim(claim text)
returns text language sql stable set search_path = ''
as $$ select nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> claim $$;

create or replace function kova_private.mfa_required()
returns boolean language sql stable security definer set search_path = ''
as $$ select coalesce((select s.value from kova_private.settings s where s.key = 'require_admin_mfa'), 'false') = 'true' $$;

-- Authenticators an owner has vouched for. Supabase lets a first-factor (aal1) session enrol a first TOTP
-- factor, so on its own "aal2" only proves the session used SOME factor on the account, possibly one that
-- whoever stole the password just enrolled. With two-factor required, an admin's session therefore counts
-- only when every verified factor on the account is approved here (and there is at least one). Factors are
-- individually approved by an owner (admin_approve_mfa_factor). The switch never approves factors.
-- Owners also approve new phones and recoveries after removing a lost factor (admin_reject_mfa_factor).
-- No foreign key to auth.mfa_factors (owned by Supabase Auth); factor ids are random and never reused.
create table if not exists kova_private.admin_mfa_approvals (
    factor_id uuid primary key,
    -- A concurrent revocation must remove or prevent the approval before a subsequent grant.
    user_id uuid not null references public.admin_users (user_id) on delete cascade,
    approved_by uuid references auth.users (id) on delete set null,
    approved_at timestamptz not null default now()
);
-- A database that ran an earlier revision of 0027 (a staging rehearsal) has this table keyed to auth.users,
-- with a trigger that deleted approvals after the admin row went. That trigger runs too late to stop an
-- approval racing the revocation, so move the key to admin_users and drop the trigger.
do $$ begin
    if not exists (select 1 from pg_constraint where conrelid = 'kova_private.admin_mfa_approvals'::regclass
                     and contype = 'f' and confrelid = 'public.admin_users'::regclass) then
        delete from kova_private.admin_mfa_approvals a where not exists (select 1 from public.admin_users u where u.user_id = a.user_id);
        alter table kova_private.admin_mfa_approvals drop constraint if exists admin_mfa_approvals_user_id_fkey;
        alter table kova_private.admin_mfa_approvals add constraint admin_mfa_approvals_user_id_fkey
            foreign key (user_id) references public.admin_users (user_id) on delete cascade;
    end if;
end $$;
drop trigger if exists drop_mfa_approvals on public.admin_users;
drop function if exists kova_private.drop_mfa_approvals();
-- When the approval was vouched for under required two-factor. Null: approved while two-factor was optional,
-- when a password alone could enrol a factor and approve it from the aal2 session that factor made. Such an
-- approval counts only after an owner confirms it by name when switching two-factor on (admin_set_require_mfa).
alter table kova_private.admin_mfa_approvals add column if not exists confirmed_at timestamptz;
revoke all on kova_private.admin_mfa_approvals from public, anon, authenticated;

-- While two-factor is required only confirmed approvals count (see confirmed_at above). While it is optional
-- every approval counts, so an owner can switch it on from a session through a not yet confirmed factor (the
-- switch confirms it in the same call).
create or replace function kova_private.approval_counts(confirmed_at timestamptz)
returns boolean language sql stable security definer set search_path = ''
as $$ select confirmed_at is not null or not kova_private.mfa_required() $$;

create or replace function kova_private.mfa_factors_approved(uid uuid)
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from auth.mfa_factors f where f.user_id = uid and f.status::text = 'verified')
         and not exists (select 1 from auth.mfa_factors f
                          where f.user_id = uid and f.status::text = 'verified'
                            and not exists (select 1 from kova_private.admin_mfa_approvals a where a.factor_id = f.id and a.user_id = uid
                                              and kova_private.approval_counts(a.confirmed_at))) $$;

-- The session behind the token is itself aal2, through a factor that is still verified and approved.
-- Supabase records that factor on the session (auth.sessions.factor_id) and drops the session to aal1 when the
-- factor is removed, so an older aal2 token stops counting once the factor that made it is gone, even while
-- the account has another approved factor.
create or replace function kova_private.session_factor_approved()
returns boolean language plpgsql stable security definer set search_path = ''
as $$
declare sid uuid;
begin
    begin sid := nullif(kova_private.jwt_claim('session_id'), '')::uuid; exception when others then return false; end;
    if sid is null then return false; end if;
    return exists (select 1 from auth.sessions s
                     join auth.mfa_factors f on f.id = s.factor_id and f.user_id = s.user_id and f.status::text = 'verified'
                     join kova_private.admin_mfa_approvals a on a.factor_id = f.id and a.user_id = f.user_id
                                                              and kova_private.approval_counts(a.confirmed_at)
                    where s.id = sid and s.user_id = auth.uid() and s.aal::text = 'aal2');
end $$;

-- True unless MFA is required and the session is not aal2 through an approved factor, with only owner-approved
-- factors on the account.
create or replace function kova_private.mfa_ok()
returns boolean language sql stable security definer set search_path = ''
as $$ select not kova_private.mfa_required()
          or (coalesce(kova_private.jwt_claim('aal'), 'aal1') = 'aal2' and kova_private.mfa_factors_approved(auth.uid())
              and kova_private.session_factor_approved()) $$;

-- Applying over an earlier revision of 0027 that already requires two-factor: approvals made before
-- confirmed_at existed are unconfirmed and stop counting at sign-in. Never switch two-factor off here. Stale
-- rows (factors since removed or no longer verified) are dropped first and never decide anything. If, among
-- active factors, some owner gets in today but no owner would afterwards, stop the whole migration (one
-- transaction: nothing changes) with the break-glass step; otherwise name the admins an owner must re-approve.
do $$
declare affected text;
begin
    delete from kova_private.admin_mfa_approvals a
     where not exists (select 1 from auth.mfa_factors f where f.id = a.factor_id and f.user_id = a.user_id and f.status::text = 'verified');
    -- Whenever two-factor is required, whatever the earlier revision left (unconfirmed approvals, or none at all
    -- from a revision before approvals existed), at least one owner must still get in afterwards.
    if not kova_private.mfa_required() then return; end if;
    drop table if exists pg_temp.kova_mfa_upgrade;
    create temp table kova_mfa_upgrade on commit drop as
        -- Same eligibility as admin_ok() at sign-in: a disabled (banned) account never gets in, now or after.
        select u.user_id, u.role,
               not exists (select 1 from auth.users b where b.id = u.user_id and b.banned_until > now())
               and exists (select 1 from auth.mfa_factors f where f.user_id = u.user_id and f.status::text = 'verified')
               and not exists (select 1 from auth.mfa_factors f where f.user_id = u.user_id and f.status::text = 'verified'
                                and not exists (select 1 from kova_private.admin_mfa_approvals a where a.factor_id = f.id and a.user_id = u.user_id)) as gets_in_now,
               not exists (select 1 from auth.users b where b.id = u.user_id and b.banned_until > now())
               and exists (select 1 from auth.mfa_factors f where f.user_id = u.user_id and f.status::text = 'verified')
               and not exists (select 1 from auth.mfa_factors f where f.user_id = u.user_id and f.status::text = 'verified'
                                and not exists (select 1 from kova_private.admin_mfa_approvals a where a.factor_id = f.id and a.user_id = u.user_id
                                                  and a.confirmed_at is not null)) as gets_in_after
          from public.admin_users u;
    if not exists (select 1 from kova_mfa_upgrade where role = 'owner' and gets_in_after) then
        raise exception 'Migration 0027 stopped, nothing was changed: two-factor is required and no owner who can sign in (not disabled) has every verified authenticator confirmed-approved, so applying would lock all owners out of Tower.'
            using errcode = 'P0001',
                  hint = 'Break-glass (docs/security-migration.md, "Applying over unconfirmed approvals"): either confirm your own recognised authenticators in the SQL editor, or switch two-factor off yourself (update kova_private.settings set value = ''false'' where key = ''require_admin_mfa''), then apply 0027 again.';
    end if;
    select string_agg(user_id::text, ', ') into affected from kova_mfa_upgrade where gets_in_now and not gets_in_after;
    if affected is not null then
        raise warning 'Two-factor stays required. These admins have unconfirmed approvals and wait until an owner approves their authenticator again on the Admins page: %', affected;
    end if;
end $$;

-- The access token's session still exists. Signing someone out (admin_sign_out_user, or their own sign-out)
-- deletes it, so an already-issued token stops working for admin actions at once, not when it expires.
create or replace function kova_private.jwt_session_id()
returns uuid language plpgsql stable set search_path = ''
as $$ begin
    return nullif(kova_private.jwt_claim('session_id'), '')::uuid;
exception when others then return null;
end $$;
create or replace function kova_private.session_live()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from auth.sessions s where s.id = kova_private.jwt_session_id() and s.user_id = auth.uid()) $$;
-- Admin access also ends the moment an account is disabled (admin_set_banned also signs it out).
create or replace function kova_private.admin_ok()
returns boolean language sql stable security definer set search_path = ''
as $$ select kova_private.mfa_ok() and kova_private.session_live()
          and not exists (select 1 from auth.users u where u.id = auth.uid() and u.banned_until > now()) $$;

-- An owner acting on authenticators. Unlike admin_is_owner() this does not need every factor on the owner's own
-- account approved: a sole owner who adds a second phone under required two-factor must still be able to approve
-- it. admin_approve_mfa_factor separately requires an aal2 session through an approved factor (or the factor
-- being approved).
create or replace function kova_private.owner_for_mfa()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_users a where a.user_id = auth.uid() and a.role = 'owner')
          and kova_private.session_live()
          and not exists (select 1 from auth.users u where u.id = auth.uid() and u.banned_until > now()) $$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_users where user_id = auth.uid()) and kova_private.admin_ok(); $$;
create or replace function public.admin_role()
returns text language sql stable security definer set search_path = ''
as $$ select role from public.admin_users where user_id = auth.uid() and kova_private.admin_ok(); $$;
create or replace function public.admin_can_write()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_users where user_id = auth.uid() and role in ('owner', 'editor')) and kova_private.admin_ok(); $$;
create or replace function public.admin_is_owner()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admin_users where user_id = auth.uid() and role = 'owner') and kova_private.admin_ok(); $$;

-- What Tower needs to know before is_admin() can be true: is this account listed, is MFA required, what
-- assurance level the session has, and whether an owner has approved the account's authenticators.
-- Answers only about the caller.
create or replace function public.admin_mfa_status()
returns json language sql stable security definer set search_path = ''
as $$ select json_build_object(
    'listed', exists (select 1 from public.admin_users where user_id = auth.uid()),
    'role', (select role from public.admin_users where user_id = auth.uid()),
    'required', kova_private.mfa_required(),
    'aal', coalesce(kova_private.jwt_claim('aal'), 'aal1'),
    'approved', kova_private.mfa_factors_approved(auth.uid())
                and (coalesce(kova_private.jwt_claim('aal'), 'aal1') <> 'aal2' or kova_private.session_factor_approved()),
    -- Factors that do not count yet: not approved, or (while two-factor is required) approved but unconfirmed.
    -- Same rule as approved_factors and mfa_factors_approved.
    'unapproved', (select count(*) from auth.mfa_factors f where f.user_id = auth.uid() and f.status::text = 'verified'
                     and not exists (select 1 from kova_private.admin_mfa_approvals a where a.factor_id = f.id
                                       and a.user_id = f.user_id and kova_private.approval_counts(a.confirmed_at))),
    -- An owner held out by their own new authenticator who can approve it from this session (Tower then offers
    -- the approval on its waiting screen instead of sending them to the Admins page they cannot open).
    'can_approve', kova_private.owner_for_mfa() and coalesce(kova_private.jwt_claim('aal'), 'aal1') = 'aal2'
                   and kova_private.session_factor_approved(),
    -- The caller's own approved (and, while required, confirmed) factors, so Tower challenges one that counts
    -- rather than a new phone still waiting. Only the caller's own ids; nothing about other accounts.
    'approved_factors', coalesce((select json_agg(f.id order by f.created_at) from auth.mfa_factors f
                                    join kova_private.admin_mfa_approvals a on a.factor_id = f.id and a.user_id = f.user_id
                                   where f.user_id = auth.uid() and f.status::text = 'verified'
                                     and kova_private.approval_counts(a.confirmed_at)), '[]'::json)) $$;

-- Owners only. Turning it on needs an aal2 session through an approved factor (so the owner who flips it
-- cannot lock themselves out) and every admin's verified authenticators approved one by one beforehand
-- (admin_approve_mfa_factor, after checking each with its admin). Nothing is approved here: a factor added
-- after the owner's review stays unapproved, and switching it on again changes nothing. An admin who would
-- only enrol after the switch would do it from a first-factor session, which is exactly what someone holding
-- a stolen password can do, so the switch also refuses while any admin has no approved factor.
-- Approvals made while two-factor was optional (confirmed_at null) must be listed in confirmed_factors: Tower
-- shows each with its account, name and approver, and the owner confirms them by name. Any such approval left
-- out (including one made after Tower loaded the list) refuses the switch.
drop function if exists public.admin_set_require_mfa(boolean);
create or replace function public.admin_set_require_mfa(enabled boolean, confirmed_factors uuid[] default null)
returns void language plpgsql security definer set search_path = ''
as $$
declare missing integer; unconfirmed integer;
begin
    perform pg_advisory_xact_lock(hashtextextended('kova-admin-mfa', 0));
    if enabled is null then raise exception 'Choose whether two-factor is required' using errcode = '22023'; end if;
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    if enabled then
        if coalesce(kova_private.jwt_claim('aal'), 'aal1') <> 'aal2' or not kova_private.session_factor_approved() then
            raise exception 'Sign in with an approved authenticator before requiring two-factor' using errcode = '42501';
        end if;
        select count(*) into missing from public.admin_users a where not kova_private.mfa_factors_approved(a.user_id);
        if missing > 0 then
            raise exception '% admin(s) have no authenticator yet, or one an owner has not approved: approve or remove them on the Admins page first', missing
                using errcode = '42501';
        end if;
        -- Approvals of factors that have since been removed no longer matter.
        delete from kova_private.admin_mfa_approvals ap
         where not exists (select 1 from auth.mfa_factors f where f.id = ap.factor_id and f.user_id = ap.user_id);
        if array_position(confirmed_factors, null) is not null then
            raise exception 'Confirmed authenticators cannot include an empty id' using errcode = '22023';
        end if;
        -- Null-safe: an approval counts as confirmed here only if its id is listed.
        select count(*) into unconfirmed from kova_private.admin_mfa_approvals ap
         where ap.confirmed_at is null and not coalesce(ap.factor_id = any(coalesce(confirmed_factors, '{}')), false);
        if unconfirmed > 0 then
            raise exception '% authenticator approval(s) were made while two-factor was optional: confirm each one by name first', unconfirmed
                using errcode = '42501';
        end if;
        update kova_private.admin_mfa_approvals ap set confirmed_at = now()
         where ap.confirmed_at is null and ap.factor_id = any(confirmed_factors);
    end if;
    insert into kova_private.settings (key, value) values ('require_admin_mfa', case when enabled then 'true' else 'false' end)
    on conflict (key) do update set value = excluded.value;
    insert into public.admin_audit_log (actor, action, target_type, target_id, details)
    values (auth.uid(), 'admin_mfa_' || case when enabled then 'required' else 'optional' end, 'config', 'require_admin_mfa',
            case when enabled and cardinality(confirmed_factors) > 0 then jsonb_build_object('confirmed', to_jsonb(confirmed_factors)) end);
end $$;

-- Every admin's verified authenticators, with whether an owner approved them (Admins page). Names and dates
-- only, never secrets.
-- approved_by is the owner who vouched; confirmed is false for an approval made while two-factor was optional.
-- Owners also see them while their own new factor waits, from an aal2 session through an approved factor, so
-- they can approve it.
drop function if exists public.admin_mfa_factors();
create or replace function public.admin_mfa_factors()
returns table (user_id uuid, factor_id uuid, friendly_name text, created_at timestamptz, approved boolean, approved_at timestamptz,
               approved_by uuid, confirmed boolean)
language plpgsql stable security definer set search_path = ''
as $$ begin
    -- The owner branch needs the same session as can_approve (aal2 through an approved factor): a password alone
    -- never lists anyone's authenticators.
    if not (public.is_admin() or (kova_private.owner_for_mfa() and coalesce(kova_private.jwt_claim('aal'), 'aal1') = 'aal2'
                                  and kova_private.session_factor_approved())) then
        raise exception 'Not an admin' using errcode = '42501';
    end if;
    return query select f.user_id, f.id, left(f.friendly_name, 80)::text, f.created_at, ap.factor_id is not null, ap.approved_at,
                        ap.approved_by, ap.confirmed_at is not null
        from auth.mfa_factors f join public.admin_users a on a.user_id = f.user_id
        left join kova_private.admin_mfa_approvals ap on ap.factor_id = f.id and ap.user_id = f.user_id
       where f.status::text = 'verified' order by f.user_id, f.created_at;
end $$;

-- An owner vouches for an admin's authenticator (after checking with them out of band that they added it).
create or replace function public.admin_approve_mfa_factor(factor uuid)
returns void language plpgsql security definer set search_path = ''
as $$ declare owner_of uuid; begin
    perform pg_advisory_xact_lock(hashtextextended('kova-admin-mfa', 0));
    if not kova_private.owner_for_mfa() then raise exception 'Owners only' using errcode = '42501'; end if;
    select f.user_id into owner_of from auth.mfa_factors f
     where f.id = factor and f.status::text = 'verified' and exists (select 1 from public.admin_users a where a.user_id = f.user_id);
    if owner_of is null then raise exception 'No such verified authenticator on an admin account' using errcode = 'P0002'; end if;
    -- An owner approving their own authenticator proves they hold it: this session must have used a code from
    -- that authenticator (or from one already approved). While two-factor is required only a session through an
    -- already approved factor approves anything: an owner account with no approved factor (granted while it was
    -- required) could otherwise approve a factor enrolled with its password alone.
    if coalesce(kova_private.jwt_claim('aal'), 'aal1') <> 'aal2' or not (
        kova_private.session_factor_approved() or (not kova_private.mfa_required() and owner_of = auth.uid() and exists (
            select 1 from auth.sessions s where s.id = kova_private.jwt_session_id()
              and s.user_id = owner_of and s.factor_id = factor and s.aal::text = 'aal2'
        ))
    ) then raise exception 'Sign in with an approved authenticator first (or use the one you are approving for yourself)' using errcode = '42501'; end if;
    insert into kova_private.admin_mfa_approvals as ap (factor_id, user_id, approved_by, confirmed_at)
    values (factor, owner_of, auth.uid(), case when kova_private.mfa_required() then now() end)
    on conflict (factor_id) do update set approved_by = excluded.approved_by, approved_at = now(), confirmed_at = excluded.confirmed_at
     where ap.confirmed_at is null and excluded.confirmed_at is not null;
    -- Already approved, and nothing to confirm (two-factor optional, or already confirmed): no change, no log.
    if not found then return; end if;
    perform public.admin_log('admin_mfa_factor_approved', 'user', owner_of::text, jsonb_build_object('factor', factor));
end $$;

-- An owner removes an admin's authenticator (one they do not recognise, or a lost phone) and signs that admin
-- out everywhere. The admin then enrols a new one, which an owner approves.
create or replace function public.admin_reject_mfa_factor(factor uuid)
returns void language plpgsql security definer set search_path = ''
as $$ declare owner_of uuid; n integer; begin
    perform pg_advisory_xact_lock(hashtextextended('kova-admin-mfa', 0));
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    select f.user_id into owner_of from auth.mfa_factors f
     where f.id = factor and exists (select 1 from public.admin_users a where a.user_id = f.user_id);
    if owner_of is null then raise exception 'No such authenticator on an admin account' using errcode = 'P0002'; end if;
    if owner_of = auth.uid() then raise exception 'Remove your own authenticator in System → Security' using errcode = '42501'; end if;
    delete from auth.mfa_factors f where f.id = factor;
    delete from kova_private.admin_mfa_approvals ap where ap.factor_id = factor;
    delete from auth.sessions s where s.user_id = owner_of;
    get diagnostics n = row_count;
    perform public.admin_log('admin_mfa_factor_removed', 'user', owner_of::text, jsonb_build_object('factor', factor, 'sessions', n));
end $$;

create or replace function public.admin_whoami()
returns json language plpgsql stable security definer set search_path = ''
as $$ begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return (select json_build_object('role', a.role, 'digest', a.digest,
                'mfa_required', coalesce((select s.value from kova_private.settings s where s.key = 'require_admin_mfa'), 'false') = 'true',
                'aal', coalesce(kova_private.jwt_claim('aal'), 'aal1'))
              from public.admin_users a where a.user_id = auth.uid());
end $$;

-- E-mail addresses for viewers: first letter and domain only, and only when the whole value is one address.
-- Anything else (free-text contacts such as "me@x.com or 555-0100") is fully redacted.
create or replace function kova_private.mask_email(e text)
returns text language sql immutable set search_path = ''
as $$ select case when e is null then null
                  when e ~ '^[^@[:space:]]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$' then left(e, 1) || '•••@' || split_part(e, '@', 2)
                  else '•••' end $$;
create or replace function kova_private.email_for(e text, pii boolean)
returns text language sql immutable set search_path = ''
as $$ select case when pii then e else kova_private.mask_email(e) end $$;

-- ===========================================================================================
-- 1. Rate limiter
-- ===========================================================================================
create table if not exists kova_private.rate_hits (
    key text not null,
    window_start timestamptz not null,
    hits integer not null default 0,
    primary key (key, window_start)
);
create index if not exists rate_hits_window_idx on kova_private.rate_hits (window_start);
revoke all on kova_private.rate_hits from public, anon, authenticated;

-- One request header, from PostgREST's request.headers GUC.
create or replace function kova_private.request_header(name text)
returns text language sql stable set search_path = ''
as $$ select nullif(trim(nullif(current_setting('request.headers', true), '')::json ->> name), '') $$;

-- Where the caller's IP comes from: exactly one header, set by the edge in front of the API, which a caller
-- cannot supply. kova_private.settings 'ip_header' names it (cf-connecting-ip, x-real-ip,
-- or 'none', the default for global ceilings only). No fallback to x-forwarded-for, whose first hop the caller
-- writes. Null when the configured header is absent. Off ('none') until the owner has checked, from outside,
-- that the edge overwrites the header (docs/security-migration.md, "IP header"): until then signed-out
-- callers are held only by the global ceilings.
insert into kova_private.settings (key, value) values ('ip_header', 'none') on conflict (key) do nothing;
create or replace function kova_private.client_ip(out ip text, out source text)
language plpgsql stable security definer set search_path = ''
as $$ begin
    begin
        source := coalesce((select s.value from kova_private.settings s where s.key = 'ip_header'), 'none');
        if source not in ('cf-connecting-ip', 'x-real-ip') then ip := null; source := null; return; end if;
        ip := left(kova_private.request_header(source), 64);
        if ip is null then source := null; end if;
    exception when others then ip := null; source := null;
    end;
end $$;
revoke all on function kova_private.client_ip() from public, anon, authenticated;

-- Who is asking: the account when signed in, else a salted hash of the client IP. Null when signed out and
-- no IP header is present: callers then skip the per-caller limit (the global ceiling still applies), so a
-- missing header can never pool every signed-out app into one bucket.
create or replace function kova_private.client_key()
returns text language plpgsql stable security definer set search_path = ''
as $$
declare ip text := (kova_private.client_ip()).ip;
begin
    if auth.uid() is not null then return 'u:' || auth.uid()::text; end if;
    if ip is null then return null; end if;
    return 'ip:' || encode(sha256(convert_to(left(ip, 64) || ':' || coalesce((select s.value from kova_private.settings s where s.key = 'rate_salt'), ''), 'UTF8')), 'hex');
end $$;

-- For the owner: which header the limiter keys signed-out callers on, and for each candidate header an
-- 8-character salted fingerprint of the address it carries (never the address). Call it once normally and
-- once with a forged copy of a header: if that header's fingerprint changes, the caller controls it.
-- Example: 'using none · cf-connecting-ip 1a2b3c4d · x-real-ip -'
create or replace function public.admin_request_ip_source()
returns text language plpgsql stable security definer set search_path = ''
as $$
declare h text; out text; salt text := coalesce((select s.value from kova_private.settings s where s.key = 'rate_salt'), '');
begin
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    out := 'using ' || coalesce((select s.value from kova_private.settings s where s.key = 'ip_header'), 'none');
    foreach h in array array['cf-connecting-ip', 'x-real-ip'] loop
        out := out || ' · ' || h || ' ' || coalesce(left(encode(sha256(convert_to(left(kova_private.request_header(h), 64) || ':' || salt, 'UTF8')), 'hex'), 8), '-');
    end loop;
    return out;
end $$;

-- Owners switch the trusted header once they have checked it (see admin_request_ip_source).
create or replace function public.admin_set_ip_header(header text)
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    if header not in ('none', 'cf-connecting-ip', 'x-real-ip') then raise exception 'Unknown header' using errcode = '22023'; end if;
    update kova_private.settings set value = header where key = 'ip_header';
    perform public.admin_log('ip_header_set', 'setting', 'ip_header', jsonb_build_object('header', header));
end $$;

-- Counts p_n hits for key in the current window. True while the count is within limit.
create or replace function kova_private.take_n(p_key text, p_n integer, p_limit integer, p_window interval)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
declare w timestamptz := date_bin(p_window, now(), timestamptz '2000-01-01 00:00:00+00'); taken boolean;
begin
    if p_n <= 0 then return true; end if;
    if p_n > p_limit then return false; end if;
    insert into kova_private.rate_hits as r (key, window_start, hits) values (left(p_key, 200), w, p_n)
    on conflict (key, window_start) do update set hits = r.hits + p_n
      where r.hits <= p_limit - p_n;
    taken := found;
    if taken and random() < 0.005 then delete from kova_private.rate_hits where window_start < now() - interval '2 days'; end if;
    return taken;
end $$;
create or replace function kova_private.take(p_key text, p_limit integer, p_window interval)
returns boolean language sql volatile security definer set search_path = ''
as $$ select kova_private.take_n(p_key, 1, p_limit, p_window) $$;

-- The global ceiling's key for a scope. Each caller class has its own ceiling, so one anonymous script (with
-- no trusted IP header to tell callers apart), or a batch of fresh sign-ups, cannot use up the allowance
-- established accounts rely on.
-- Classes: 'service' (the service role, never counted with app traffic), 'anon' (signed out), 'new' (accounts
-- in their first day, which scripted sign-ups can mint in bulk) and 'auth' (established accounts).
create or replace function kova_private.caller_class()
returns text language sql stable security definer set search_path = ''
as $$ select case when coalesce(kova_private.jwt_claim('role'), '') = 'service_role' then 'service'
                  when auth.uid() is null then 'anon'
                  when coalesce((select u.created_at from auth.users u where u.id = auth.uid()), now()) > now() - interval '24 hours' then 'new'
                  else 'auth' end $$;
create or replace function kova_private.global_key(p_scope text)
returns text language sql stable set search_path = ''
as $$ select p_scope || ':global:' || kova_private.caller_class() $$;

-- Per-caller limit, then a global daily ceiling for the scope. silent: return false instead of raising.
-- Raises SQLSTATE PT429, which PostgREST turns into HTTP 429.
create or replace function kova_private.enforce(p_scope text, p_limit integer, p_window interval, p_daily_global integer, p_silent boolean default false)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
declare k text := kova_private.client_key();
begin
    if (k is not null and not kova_private.take(p_scope || ':' || k, p_limit, p_window))
       or not kova_private.take(kova_private.global_key(p_scope), p_daily_global, interval '1 day') then
        raise exception 'Too many requests, try again later' using errcode = 'PT429';
    end if;
    return true;
exception when sqlstate 'PT429' then
    if p_silent then return false; end if;
    raise;
end $$;

-- True for calls made through the API with the anon or authenticated key (not the SQL editor or service role).
create or replace function kova_private.from_api()
returns boolean language sql stable set search_path = ''
as $$ select coalesce(kova_private.jwt_claim('role'), '') in ('anon', 'authenticated') $$;

-- ===========================================================================================
-- 2. Traffic reports
-- ===========================================================================================
do $$ begin
    if to_regclass('kova_private.traffic_reports') is null and to_regclass('public.traffic_reports') is not null
       and (select relkind from pg_class where oid = 'public.traffic_reports'::regclass) = 'r' then
        alter table public.traffic_reports set schema kova_private;
    end if;
end $$;

alter table kova_private.traffic_reports add column if not exists hidden_at timestamptz;
alter table kova_private.traffic_reports add column if not exists hidden_reason text;
do $$ begin
    if not exists (select 1 from pg_constraint where conrelid = 'kova_private.traffic_reports'::regclass and conname = 'traffic_reports_not_future') then
        alter table kova_private.traffic_reports add constraint traffic_reports_not_future check (created_at <= now() + interval '5 minutes') not valid;
    end if;
    if not exists (select 1 from pg_constraint where conrelid = 'kova_private.traffic_reports'::regclass and conname = 'traffic_reports_sane') then
        alter table kova_private.traffic_reports add constraint traffic_reports_sane
            check (latitude between -90 and 90 and longitude between -180 and 180 and char_length(kind) between 1 and 40) not valid;
    end if;
end $$;
-- Rows filed before this migration with a time in the future would stay "fresh" until then: move them just
-- outside the two-hour window (admins still see them), then check every row.
update kova_private.traffic_reports set created_at = now() - interval '2 hours 1 minute' where created_at > now() + interval '5 minutes';
alter table kova_private.traffic_reports validate constraint traffic_reports_not_future;
create index if not exists traffic_reports_hidden_idx on kova_private.traffic_reports (hidden_at) where hidden_at is not null;

-- Browser roles never touch the base table or the private schema again.
revoke all on kova_private.traffic_reports from public, anon, authenticated;
grant all on kova_private.traffic_reports to service_role;
revoke all on schema kova_private from public, anon, authenticated;
grant usage on schema kova_private to service_role;

-- Owner-run view: the rows a caller may see are decided here, not by the base table's policies.
-- Signed out: nothing. Admins: everything with real reporter ids. Everyone else: their own reports, and
-- other people's that are under two hours old and not hidden, with the reporter replaced by zeros.
do $$ begin
    if to_regclass('public.traffic_reports') is null then
        execute 'create view public.traffic_reports as select r.id, r.user_id, r.kind, r.latitude, r.longitude, r.created_at from kova_private.traffic_reports r';
    end if;
end $$;
create or replace view public.traffic_reports with (security_barrier = true) as
select r.id,
       case when r.user_id = (select auth.uid()) or (select public.is_admin()) then r.user_id
            else '00000000-0000-0000-0000-000000000000'::uuid end as user_id,
       r.kind, r.latitude, r.longitude, r.created_at
from kova_private.traffic_reports r
where (select auth.uid()) is not null
  and ((select public.is_admin())
       or (r.hidden_at is null
           and (r.user_id = (select auth.uid())
                or (r.created_at > now() - interval '2 hours' and r.created_at <= now() + interval '5 minutes'))));
alter view public.traffic_reports set (security_invoker = false, security_barrier = true);
alter view public.traffic_reports alter column id drop default;
alter view public.traffic_reports alter column created_at drop default;
comment on view public.traffic_reports is 'Traffic reports as each caller may see them (owner-run). Base table: kova_private.traffic_reports. Writes go through INSTEAD OF triggers.';

-- Accounts that may not file or flag. Shape from the iOS schema.sql; created here if missing.
create table if not exists public.blocked_reporters (
    user_id uuid primary key references auth.users (id) on delete cascade,
    reason text,
    created_at timestamptz not null default now()
);
alter table public.blocked_reporters enable row level security;
revoke all on public.blocked_reporters from public, anon, authenticated;

create or replace function public.is_blocked_reporter()
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.blocked_reporters where user_id = auth.uid()); $$;

-- Insert: the server decides id, reporter and time.
create or replace function public.traffic_reports_insert()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare uid uuid := auth.uid();
begin
    if uid is null then raise exception 'Sign in to report' using errcode = '42501'; end if;
    if new.user_id is not null and new.user_id <> uid then raise exception 'Reports are filed as yourself' using errcode = '42501'; end if;
    if exists (select 1 from public.blocked_reporters b where b.user_id = uid) then
        raise exception 'This account cannot file reports' using errcode = '42501';
    end if;
    if new.latitude is null or new.longitude is null or not (new.latitude between -90 and 90) or not (new.longitude between -180 and 180) then
        raise exception 'Report location is out of range' using errcode = '22023';
    end if;
    if new.kind is null or char_length(new.kind) not between 1 and 40 then raise exception 'Unknown report kind' using errcode = '22023'; end if;
    -- Accounts in their first day file at most 3 an hour (flags wait a full day), so a batch of fresh sign-ups
    -- cannot flood the map; established accounts get 10.
    perform kova_private.enforce('report',
        case when coalesce((select u.created_at from auth.users u where u.id = uid), now()) > now() - interval '24 hours' then 3 else 10 end,
        interval '1 hour', 5000);
    insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
    values (gen_random_uuid(), uid, new.kind, new.latitude, new.longitude, now())
    returning id, user_id, kind, latitude, longitude, created_at
         into new.id, new.user_id, new.kind, new.latitude, new.longitude, new.created_at;
    return new;
end $$;

-- Delete: the reporter, or an editor/owner. Anything else is skipped, like a row RLS hides (0 rows).
-- A report hidden by flags waits for an editor: its author cannot withdraw it (and its flags) meanwhile. The
-- rule sits in the DELETE's own predicate, so a report hidden by a flag that commits while this delete waits
-- on the row is re-checked and kept (read committed re-evaluates the predicate on the new row version).
create or replace function public.traffic_reports_delete()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare uid uuid := auth.uid(); editor boolean;
begin
    if uid is null then return null; end if;
    editor := public.admin_can_write();
    -- An editor's delete is a moderation decision: a hidden report is not also kept for review.
    if editor then perform set_config('kova.moderation_decision', old.id::text, true); end if;
    delete from kova_private.traffic_reports r
     where r.id = old.id and (editor or (r.user_id = uid and r.hidden_at is null));
    if not found then return null; end if;
    return old;
end $$;

drop trigger if exists traffic_reports_insert on public.traffic_reports;
create trigger traffic_reports_insert instead of insert on public.traffic_reports for each row execute function public.traffic_reports_insert();
drop trigger if exists traffic_reports_delete on public.traffic_reports;
create trigger traffic_reports_delete instead of delete on public.traffic_reports for each row execute function public.traffic_reports_delete();

revoke all on public.traffic_reports from public, anon, authenticated;
grant select, insert, delete on public.traffic_reports to authenticated;
grant select on public.traffic_reports to anon;  -- signed-out reads stay an empty list, as before
grant all on public.traffic_reports to service_role;

-- Tower's per-user report list, with explicit columns (no row type from the private schema).
drop function if exists public.admin_user_reports(uuid, integer);
create function public.admin_user_reports(target uuid, page_size integer default 100)
returns table (id uuid, user_id uuid, kind text, latitude double precision, longitude double precision, created_at timestamptz, hidden_at timestamptz)
language plpgsql stable security definer set search_path = ''
as $$ begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query select r.id, r.user_id, r.kind::text, r.latitude::double precision, r.longitude::double precision, r.created_at, r.hidden_at
        from kova_private.traffic_reports r where r.user_id = target
        order by r.created_at desc limit least(greatest(page_size, 1), 500);
end $$;

-- Old reports go; ones hidden by flags stay until an editor decides them in Moderation.
create or replace function public.admin_purge_reports(older_than_days integer)
returns integer language plpgsql security definer set search_path = ''
as $$ declare n integer; begin
    if not public.admin_can_write() then raise exception 'Editors and owners only' using errcode = '42501'; end if;
    if older_than_days < 1 then raise exception 'Cutoff must be at least one day' using errcode = '22023'; end if;
    delete from kova_private.traffic_reports where created_at < now() - make_interval(days => older_than_days) and hidden_at is null;
    get diagnostics n = row_count;
    perform public.admin_log('reports_purged', 'report', 'bulk', jsonb_build_object('older_than_days', older_than_days, 'deleted', n));
    return n;
end $$;

-- Nothing private is streamed over Realtime.
do $$ declare r record; begin
    if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
        for r in select schemaname, tablename from pg_publication_tables
                  where pubname = 'supabase_realtime'
                    and (schemaname = 'kova_private'
                         or (schemaname = 'public' and tablename in ('traffic_reports', 'traffic_report_flags', 'blocked_reporters', 'feedback',
                             'client_errors', 'push_subscriptions', 'admin_users', 'admin_audit_log', 'admin_notes', 'admin_tags',
                             'sync_snapshots', 'app_clients', 'app_client_days', 'coverage_cells'))) loop
            execute format('alter publication supabase_realtime drop table %I.%I', r.schemaname, r.tablename);
        end loop;
    end if;
end $$;

-- ===========================================================================================
-- 3. Flags: capped, aged accounts only, hide at three, editors decide
-- ===========================================================================================
create table if not exists public.traffic_report_flags (
    report_id uuid not null references kova_private.traffic_reports (id) on delete cascade,
    flagged_by uuid not null references auth.users (id) on delete cascade,
    created_at timestamptz not null default now(),
    primary key (report_id, flagged_by)
);
create index if not exists traffic_report_flags_flagged_by_idx on public.traffic_report_flags (flagged_by);
alter table public.traffic_report_flags enable row level security;
revoke all on public.traffic_report_flags from public, anon, authenticated;
grant select, insert on public.traffic_report_flags to authenticated;  -- no select policy: rows stay unreadable
grant all on public.traffic_report_flags to service_role;
-- The old policy looked into the reports table as the caller; the checks now live in the trigger below.
drop policy if exists "Users flag others' reports" on public.traffic_report_flags;
drop policy if exists "Users flag as themselves" on public.traffic_report_flags;
create policy "Users flag as themselves" on public.traffic_report_flags for insert to authenticated
    with check (flagged_by = (select auth.uid()));

create or replace function public.traffic_report_flags_guard()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare uid uuid := auth.uid(); joined timestamptz; reporter uuid; made timestamptz; hidden timestamptz;
begin
    if not kova_private.from_api() then new.created_at := coalesce(new.created_at, now()); return new; end if;
    if uid is null or new.flagged_by is distinct from uid then raise exception 'Flags are made as yourself' using errcode = '42501'; end if;
    new.created_at := now();
    if exists (select 1 from public.blocked_reporters b where b.user_id = uid) then
        raise exception 'This account cannot flag reports' using errcode = '42501';
    end if;
    select u.created_at into joined from auth.users u where u.id = uid;
    if joined is null or joined > now() - interval '24 hours' then
        raise exception 'New accounts can flag reports after their first day' using errcode = '42501';
    end if;
    -- Flags on one report take turns (row lock until commit), so the hide trigger of the third flag always
    -- counts the two before it, however close together they arrive. A client inserting flags on several
    -- reports in one statement can deadlock (40P01) with another doing the same in a different order; the apps
    -- flag one report per request, and a retry succeeds.
    select r.user_id, r.created_at, r.hidden_at into reporter, made, hidden from kova_private.traffic_reports r where r.id = new.report_id
       for no key update;
    if not found then raise exception 'Report not found' using errcode = '23503'; end if;
    if reporter = uid then raise exception 'You cannot flag your own report' using errcode = '42501'; end if;
    -- Already hidden, expired, or already flagged by this account: nothing to add.
    if hidden is not null or made < now() - interval '2 hours' then return null; end if;
    if exists (select 1 from public.traffic_report_flags f where f.report_id = new.report_id and f.flagged_by = uid) then return null; end if;
    perform kova_private.enforce('flag', 10, interval '1 hour', 2000);
    return new;
end $$;
drop trigger if exists traffic_report_flags_guard on public.traffic_report_flags;
create trigger traffic_report_flags_guard before insert on public.traffic_report_flags for each row execute function public.traffic_report_flags_guard();

-- Three distinct flags hide the report from everyone but admins until an editor decides.
create or replace function public.hide_heavily_flagged_report()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if (select count(distinct f.flagged_by) from public.traffic_report_flags f where f.report_id = new.report_id) >= 3 then
        update kova_private.traffic_reports set hidden_at = now(), hidden_reason = 'flags'
         where id = new.report_id and hidden_at is null;
    end if;
    return new;
end $$;
drop trigger if exists remove_heavily_flagged_report on public.traffic_report_flags;
drop function if exists public.remove_heavily_flagged_report();
drop trigger if exists hide_heavily_flagged_report on public.traffic_report_flags;
create trigger hide_heavily_flagged_report after insert on public.traffic_report_flags for each row execute function public.hide_heavily_flagged_report();

-- A hidden report that goes before an editor decided (its author deleted their account, which cascades, or a
-- service-role delete) leaves an anonymous moderation record: what, where, when and how many flags, never who.
-- It stays in the queue until an editor closes it. Editors' own deletes are decisions and are not kept.
create table if not exists kova_private.held_reports (
    report_id uuid primary key,
    kind text, latitude double precision, longitude double precision,
    reported_at timestamptz, hidden_at timestamptz, hidden_reason text,
    flags integer not null default 0,
    held_at timestamptz not null default now()
);
revoke all on kova_private.held_reports from public, anon, authenticated;
create or replace function kova_private.hold_hidden_report()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if old.hidden_at is null or coalesce(current_setting('kova.moderation_decision', true), '') = old.id::text then return old; end if;
    insert into kova_private.held_reports (report_id, kind, latitude, longitude, reported_at, hidden_at, hidden_reason, flags)
    values (old.id, old.kind, old.latitude, old.longitude, old.created_at, old.hidden_at, old.hidden_reason,
            (select count(*) from public.traffic_report_flags f where f.report_id = old.id))
    on conflict (report_id) do nothing;
    return old;
end $$;
drop trigger if exists hold_hidden_report on kova_private.traffic_reports;
create trigger hold_hidden_report before delete on kova_private.traffic_reports for each row execute function kova_private.hold_hidden_report();

-- Editors confirm (remove) or restore a hidden report. A held record (report already gone) can only be closed.
create or replace function public.admin_resolve_flagged_report(report uuid, decision text)
returns void language plpgsql security definer set search_path = ''
as $$
declare r record; h record; n integer;
begin
    if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
    if decision not in ('remove', 'restore') then raise exception 'Decision is remove or restore' using errcode = '22023'; end if;
    -- Locked first: an author's account deletion that races this decision either finishes before (the report
    -- is then found held, below) or waits until the decision is made.
    select * into r from kova_private.traffic_reports t where t.id = report for update;
    if not found then
        delete from kova_private.held_reports k where k.report_id = report returning k.* into h;
        if not found then raise exception 'Report not found' using errcode = 'P0002'; end if;
        if decision <> 'remove' then
            raise exception 'This report was deleted before review and cannot be shown again; it can only be closed' using errcode = '22023';
        end if;
        insert into public.admin_audit_log (actor, action, target_type, target_id, details)
        values (auth.uid(), 'report_flags_confirmed', 'report', report::text, jsonb_build_object('kind', h.kind, 'flags', h.flags, 'held', true));
        return;
    end if;
    select count(*) into n from public.traffic_report_flags f where f.report_id = report;
    if decision = 'remove' then
        insert into public.admin_audit_log (actor, action, target_type, target_id, details)
        values (auth.uid(), 'report_flags_confirmed', 'report', report::text, jsonb_build_object('kind', r.kind, 'flags', n, 'user_id', r.user_id));
        perform set_config('kova.moderation_decision', report::text, true);
        delete from kova_private.traffic_reports t where t.id = report;
    else
        update kova_private.traffic_reports t set hidden_at = null, hidden_reason = null where t.id = report;
        delete from public.traffic_report_flags f where f.report_id = report;
        insert into public.admin_audit_log (actor, action, target_type, target_id, details)
        values (auth.uid(), 'report_restored', 'report', report::text, jsonb_build_object('kind', r.kind, 'flags', n));
    end if;
end $$;

-- Editors and owners only. pending: everything waiting for an editor, oldest first, paged: hidden reports (whatever is left of their
-- flags) and held records. flagged: reports with flags that are still live, most recent 100.
drop function if exists public.admin_moderation();
create or replace function public.admin_moderation(pending_offset integer default 0, page_size integer default 100)
returns json language plpgsql stable security definer set search_path = ''
as $$
declare off integer := greatest(coalesce(pending_offset, 0), 0); lim integer := least(greatest(coalesce(page_size, 100), 1), 200);
begin
    -- Reporter ids and the locations of hidden reports: only for those who can decide on them (not viewers).
    if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
    return json_build_object(
        'threshold', 3,
        'hides', true,
        'flags_30d', (select count(*) from public.traffic_report_flags where created_at > now() - interval '30 days'),
        'hidden_count', (select count(*) from kova_private.traffic_reports where hidden_at is not null) + (select count(*) from kova_private.held_reports),
        'pending_offset', off,
        'pending', (select coalesce(json_agg(x order by x.hidden_at, x.report_id), '[]'::json) from (
            select * from (
                select r.id as report_id, coalesce(fc.flags, 0) as flags, fc.last, r.kind, r.latitude, r.longitude, r.user_id as reporter,
                       r.created_at as reported_at, false as removed, r.hidden_at, r.hidden_reason
                  from kova_private.traffic_reports r
                  left join lateral (select count(*) as flags, max(f.created_at) as last from public.traffic_report_flags f where f.report_id = r.id) fc on true
                 where r.hidden_at is not null
                union all
                select h.report_id, h.flags, null::timestamptz, h.kind, h.latitude, h.longitude, null::uuid, h.reported_at, true, h.hidden_at, h.hidden_reason
                  from kova_private.held_reports h) p
             order by p.hidden_at, p.report_id offset off limit lim) x),
        'flagged', (select coalesce(json_agg(x order by x.last desc), '[]'::json) from (
            select f.report_id, count(*) as flags, max(f.created_at) as last, r.kind, r.latitude, r.longitude, r.user_id as reporter, r.created_at as reported_at,
                   false as removed, r.hidden_at, r.hidden_reason
              from public.traffic_report_flags f join kova_private.traffic_reports r on r.id = f.report_id
             where r.hidden_at is null
             group by f.report_id, r.id, r.kind, r.latitude, r.longitude, r.user_id, r.created_at, r.hidden_at, r.hidden_reason
             order by max(f.created_at) desc limit 100) x),
        'flaggers', (select coalesce(json_agg(x order by x.flags desc), '[]'::json) from (
            select f.flagged_by as user_id, count(*) as flags, max(f.created_at) as last from public.traffic_report_flags f
             where f.created_at > now() - interval '30 days' group by 1 order by 2 desc limit 20) x),
        'blocked', (select coalesce(json_agg(b order by b.created_at desc), '[]'::json) from public.blocked_reporters b));
end $$;

-- Blocking another admin is an owner's call.
create or replace function public.admin_block_reporter(target uuid, reason text default null)
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
    if exists (select 1 from public.admin_users where user_id = target) and not public.admin_is_owner() then
        raise exception 'Only owners can act on another admin' using errcode = '42501';
    end if;
    if not exists (select 1 from auth.users where id = target) then raise exception 'User not found' using errcode = 'P0002'; end if;
    insert into public.blocked_reporters (user_id, reason) values (target, left(reason, 300)) on conflict (user_id) do update set reason = excluded.reason;
    insert into public.admin_audit_log (actor, action, target_type, target_id, details) values (auth.uid(), 'reporter_blocked', 'user', target::text, jsonb_build_object('reason', left(reason, 300)));
end $$;
create or replace function public.admin_unblock_reporter(target uuid)
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
    delete from public.blocked_reporters where user_id = target;
    insert into public.admin_audit_log (actor, action, target_type, target_id) values (auth.uid(), 'reporter_unblocked', 'user', target::text);
end $$;

-- ===========================================================================================
-- 4. Feedback and screenshots
-- ===========================================================================================
-- A screenshot is '<feedback id>.jpg' (lower-case UUID), the name every app uploads. Checked by a trigger
-- when a row is filed or its binding changes, so rows from before this rule can still be triaged.
alter table public.feedback drop constraint if exists feedback_screenshot_path_bound;

-- Screenshot names that were let go (their feedback deleted, or claimed as orphans). A tombstoned name can
-- never be uploaded or bound again, and only a tombstoned, unreferenced object can be deleted. Binding and
-- tombstoning take the same per-name advisory lock, so a late upload retry and a deletion cannot interleave.
create table if not exists kova_private.screenshot_tombstones (
    name text primary key,
    at timestamptz not null default now()
);
revoke all on kova_private.screenshot_tombstones from public, anon, authenticated;
create or replace function kova_private.lock_screenshot(object_name text)
returns void language sql volatile set search_path = ''
as $$ select pg_advisory_xact_lock(hashtextextended('kova-screenshot:' || object_name, 0)) $$;
create or replace function kova_private.tombstone_screenshot(object_name text)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$ begin
    perform kova_private.lock_screenshot(object_name);
    if exists (select 1 from public.feedback f where f.screenshot_path = object_name) then return false; end if;
    insert into kova_private.screenshot_tombstones (name) values (object_name) on conflict (name) do update set at = now();
    return true;
end $$;
revoke all on function kova_private.lock_screenshot(text), kova_private.tombstone_screenshot(text) from public, anon, authenticated;

-- The account that uploaded a Storage object: owner_id (text, the current column), else owner (uuid,
-- deprecated; older Storage versions fill only that). See supabase.com/docs/guides/storage/security/ownership. Read through jsonb so this works whichever columns
-- the live table has.
create or replace function kova_private.storage_owner(o jsonb)
returns text language sql immutable set search_path = ''
as $$ select coalesce(nullif(o ->> 'owner_id', ''), nullif(o ->> 'owner', '')) $$;
revoke all on function kova_private.storage_owner(jsonb) from public, anon, authenticated;

create or replace function public.feedback_screenshot_bind()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if new.screenshot_path is null then return new; end if;
    if tg_op = 'UPDATE' and new.screenshot_path is not distinct from old.screenshot_path and new.id = old.id then return new; end if;
    if new.screenshot_path <> lower(new.id::text) || '.jpg' then
        raise exception 'A screenshot is named <feedback id>.jpg' using errcode = '23514';
    end if;
    -- Lock order: the account, then the screenshot, as every deletion path takes them (delete_my_account,
    -- admin_delete_user, the auth.users trigger and iOS delete_account_queuing_revocation lock the account row,
    -- then tombstone its screenshots). Taking the screenshot lock first and the account's key-share lock later
    -- (in the foreign-key check) deadlocks against a deletion in progress. Here the insert waits for that
    -- deletion; the account is then gone, the tombstone below drops the binding and the foreign key refuses it.
    if new.user_id is not null then
        perform 1 from auth.users where id = new.user_id for key share;
    end if;
    perform kova_private.lock_screenshot(new.screenshot_path);
    -- Deleted or cleaned up meanwhile: keep the feedback, drop the dangling screenshot reference.
    if exists (select 1 from kova_private.screenshot_tombstones t where t.name = new.screenshot_path) then new.screenshot_path := null; return new; end if;
    -- Storage supplies the owner. A signed-out upload instead carries a digest of a one-use
    -- secret, submitted separately with the feedback. The secret is never stored in either row.
    if to_regclass('storage.objects') is null or not exists (
        select 1 from storage.objects o where o.bucket_id = 'feedback-screenshots' and o.name = new.screenshot_path
          and case when new.user_id is not null then kova_private.storage_owner(to_jsonb(o)) = new.user_id::text
                   else kova_private.storage_owner(to_jsonb(o)) is null
                    and kova_private.request_header('x-kova-screenshot-proof') ~ '^[0-9a-f]{32}$'
                    and o.user_metadata->>'kova_feedback_proof' =
                        encode(sha256(convert_to(kova_private.request_header('x-kova-screenshot-proof'), 'UTF8')), 'hex')
              end
    ) then
        new.screenshot_path := null;
    end if;
    return new;
end $$;
drop trigger if exists feedback_screenshot_bind on public.feedback;
create trigger feedback_screenshot_bind before insert or update of id, screenshot_path on public.feedback
    for each row execute function public.feedback_screenshot_bind();

create or replace function public.feedback_guard()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if not kova_private.from_api() then return new; end if;
    if new.user_id is not null and new.user_id is distinct from auth.uid() then
        raise exception 'Feedback is sent as yourself or anonymously' using errcode = '42501';
    end if;
    -- Same bounds as the table's checks, enforced here too in case a live table lacks them.
    if new.message is null or char_length(new.message) not between 1 and 4000 then
        raise exception 'Feedback must be 1 to 4,000 characters' using errcode = '22023';
    end if;
    if new.contact is not null and char_length(new.contact) > 254 then raise exception 'Contact is too long' using errcode = '22023'; end if;
    if new.diagnostics is not null and pg_column_size(new.diagnostics) > 4096 then raise exception 'Diagnostics are too large' using errcode = '22023'; end if;
    if new.kind is null or char_length(new.kind) > 40 then raise exception 'Unknown feedback kind' using errcode = '22023'; end if;
    new.created_at := least(coalesce(new.created_at, now()), now());
    new.status := 'new';
    new.admin_note := null;
    perform kova_private.enforce('feedback', 10, interval '1 hour', 1000);
    return new;
end $$;
drop trigger if exists feedback_guard on public.feedback;
create trigger feedback_guard before insert on public.feedback for each row execute function public.feedback_guard();

-- Contact details are personal data: Tower reads them through admin_feedback_contacts() (masked for viewers).
do $$ declare cols text; begin
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into cols
      from pg_attribute a where a.attrelid = 'public.feedback'::regclass and a.attnum > 0 and not a.attisdropped and a.attname <> 'contact';
    execute 'revoke select on public.feedback from anon, authenticated';
    execute format('grant select (%s) on public.feedback to authenticated', cols);
end $$;

create or replace function public.admin_feedback_contacts(ids uuid[])
returns table (id uuid, contact text) language plpgsql stable security definer set search_path = ''
as $$
#variable_conflict use_column
declare pii boolean := public.admin_can_write();
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query select f.id, case when pii then f.contact::text when f.contact like '%@%' then kova_private.mask_email(f.contact) when f.contact is null then null else '•••' end
        from public.feedback f where f.id = any(admin_feedback_contacts.ids[1:500]);
end $$;

-- Deletes feedback rows and returns their screenshot names, which Tower then removes from Storage
-- (a screenshot can only be removed once no feedback row points at it).
create or replace function public.admin_delete_feedback(ids uuid[])
returns text[] language plpgsql security definer set search_path = ''
as $$
declare shots text[];
begin
    if not public.admin_can_write() then raise exception 'Editors and owners only' using errcode = '42501'; end if;
    if cardinality(ids) > 500 then raise exception 'At most 500 at a time' using errcode = '22023'; end if;
    with gone as (delete from public.feedback f where f.id = any(admin_delete_feedback.ids) returning f.screenshot_path)
    select coalesce(array_agg(g.screenshot_path) filter (where g.screenshot_path is not null), '{}') into shots from gone g;
    perform kova_private.tombstone_screenshot(x) from unnest(shots) x;
    perform public.admin_log('feedback_deleted', 'feedback', 'bulk', jsonb_build_object('count', cardinality(ids), 'screenshots', cardinality(shots)));
    return shots;
end $$;

-- The audit trigger (0004) kept the first 140 characters of every feedback message an admin deleted. An
-- editor's bulk delete (admin_delete_feedback runs with the editor's claims) therefore left a copy of users'
-- text that a later account deletion cannot find or remove. Deleted feedback is now logged with its kind and
-- whether it had a screenshot, never its text, and previews already logged are removed. Same function as 0004
-- otherwise (notes keep their own preview: that text is the admins' own).
create or replace function public.admin_audit_trigger()
returns trigger language plpgsql security definer set search_path = ''
as $$
declare ttype text; tid text; act text; det jsonb;
begin
    act := lower(tg_op);
    if tg_table_name = 'admin_notes' then
        ttype := coalesce(new.target_type, old.target_type); tid := coalesce(new.target_id, old.target_id);
        act := 'note_' || case tg_op when 'INSERT' then 'added' when 'UPDATE' then 'edited' else 'deleted' end;
        det := jsonb_build_object('note_id', coalesce(new.id, old.id), 'preview', left(coalesce(new.body, old.body), 140));
    elsif tg_table_name = 'admin_tags' then
        ttype := coalesce(new.target_type, old.target_type); tid := coalesce(new.target_id, old.target_id);
        act := 'tag_' || case tg_op when 'INSERT' then 'added' else 'removed' end;
        det := jsonb_build_object('tag', coalesce(new.tag, old.tag));
    elsif tg_table_name = 'feedback' then
        ttype := 'feedback'; tid := coalesce(new.id, old.id)::text;
        if tg_op = 'DELETE' then
            act := 'feedback_deleted'; det := jsonb_build_object('kind', old.kind, 'screenshot', old.screenshot_path is not null);
        else
            act := 'feedback_updated';
            det := jsonb_strip_nulls(jsonb_build_object(
                'status', case when new.status is distinct from old.status then jsonb_build_object('from', old.status, 'to', new.status) end,
                'admin_note', case when new.admin_note is distinct from old.admin_note then 'changed' end));
        end if;
    elsif tg_table_name = 'traffic_reports' then
        ttype := 'report'; tid := old.id::text; act := 'report_deleted';
        det := jsonb_build_object('kind', old.kind, 'latitude', old.latitude, 'longitude', old.longitude, 'user_id', old.user_id);
    elsif tg_table_name = 'venues' then
        ttype := 'venue'; tid := coalesce(new.short_name, old.short_name);
        act := 'venue_' || case tg_op when 'INSERT' then 'added' when 'UPDATE' then 'updated' else 'deleted' end;
        det := case when tg_op = 'UPDATE' and new.enabled is distinct from old.enabled then jsonb_build_object('enabled', new.enabled) end;
    elsif tg_table_name = 'incident_feeds' then
        ttype := 'feed'; tid := coalesce(new.url, old.url);
        act := 'feed_' || case tg_op when 'INSERT' then 'added' when 'UPDATE' then 'updated' else 'deleted' end;
        det := case when tg_op = 'UPDATE' and new.enabled is distinct from old.enabled then jsonb_build_object('enabled', new.enabled) end;
    elsif tg_table_name = 'app_config' then
        ttype := 'config'; tid := coalesce(new.key, old.key);
        act := 'config_' || case tg_op when 'INSERT' then 'added' when 'UPDATE' then 'changed' else 'removed' end;
        det := jsonb_build_object('value', coalesce(new.value, old.value));
    end if;
    if auth.uid() is not null and public.is_admin() then
        insert into public.admin_audit_log (actor, action, target_type, target_id, details) values (auth.uid(), act, ttype, tid, det);
    end if;
    return coalesce(new, old);
end $$;
update public.admin_audit_log set details = details - 'preview'
 where action = 'feedback_deleted' and target_type = 'feedback' and details ? 'preview';

-- A deleted account's feedback goes with it, on every deletion path (the app's delete_my_account, the iOS
-- delete-account function's delete_account_queuing_revocation, Tower's admin_delete_user, and a deletion made
-- directly through Supabase Auth or the dashboard, which the auth.users trigger below covers): the rows are
-- deleted, and the account's screenshots tombstoned and queued in public.pending_screenshot_deletions for the
-- delete-account function to remove through the Storage API. Table and function as in the iOS repo's
-- supabase/schema.sql (kova-maps), byte for byte, so the result is the same whichever applies last; 0027
-- always installs it (an older or edited copy would let the audit trigger keep a preview of every deleted
-- message, or queue screenshots that belong to someone else). Only the account's own screenshots are queued:
-- every object Storage records it as uploading (including an upload whose feedback row never arrived), and a
-- name its own feedback is bound to (`<that row's id>.jpg`) unless Storage records another uploader for it.
-- A path its feedback names that someone else uploaded is left alone. One with another return type stops the
-- migration.
create table if not exists public.pending_screenshot_deletions (
    name text primary key,
    queued_at timestamptz not null default now(),
    -- The Storage API's last refusal, if a removal failed; tried again on the next run.
    last_error text
);
alter table public.pending_screenshot_deletions enable row level security;
revoke all on public.pending_screenshot_deletions from public, anon, authenticated;
grant all on public.pending_screenshot_deletions to service_role;

do $do$
declare f regprocedure := to_regprocedure('kova_private.forget_account_feedback(uuid)');
begin
    if f is not null and (select p.prorettype <> 'void'::regtype from pg_proc p where p.oid = f) then
        raise exception 'kova_private.forget_account_feedback(uuid) exists with a return type other than void. Compare it with 0027 and the iOS supabase/schema.sql, drop it, then re-run 0027.';
    end if;
    -- An edited copy with another parameter name cannot be replaced in place; nothing depends on it by oid.
    if f is not null and (select p.proargnames is distinct from array['target'] from pg_proc p where p.oid = f) then
        drop function kova_private.forget_account_feedback(uuid);
    end if;
end $do$;
-- Runs with the request's claims cleared, so the audit trigger (which logs an admin caller's feedback deletes)
-- keeps no copy of the deleted messages.
create or replace function kova_private.forget_account_feedback(target uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
    bound text[];
    shots text[] := '{}';
    tower boolean := to_regprocedure('kova_private.tombstone_screenshot(text)') is not null;
    shot text;
    -- The request's claims, put back on return. A `set request.jwt.*` clause on the function would need a
    -- superuser on hosted Supabase (42501 for its postgres role), so they are cleared and restored here; if
    -- the body fails, the rollback of its (sub)transaction restores them too.
    saved_claims text := current_setting('request.jwt.claims', true);
    saved_claim text := current_setting('request.jwt.claim', true);
    saved_sub text := current_setting('request.jwt.claim.sub', true);
begin
    perform set_config('request.jwt.claims', '', true), set_config('request.jwt.claim', '', true),
            set_config('request.jwt.claim.sub', '', true);
    -- No early RETURN below: the restore at the end must run (a caller such as delete_my_account reads
    -- auth.uid() again right after this sweep).
    -- Under Tower, the reports' own `<id>.jpg` names (what its bind trigger allows); stand-alone, none.
    with gone as (delete from public.feedback f where f.user_id = target returning f.id, f.screenshot_path)
    select coalesce(array_agg(distinct g.screenshot_path)
                    filter (where tower and g.screenshot_path = g.id::text || '.jpg'), '{}')
      into bound from gone g;
    if to_regclass('storage.objects') is not null then
        -- The account's own uploads, and a bound name only where Storage records no other uploader.
        execute $q$select coalesce(array_agg(distinct o.name::text), '{}') from storage.objects o
                    where o.bucket_id = 'feedback-screenshots'
                      and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', '')) = $1$q$
            into strict shots using target::text;
        execute $q$select coalesce(array_agg(b.name), '{}') from unnest($1) as b(name)
                    where not exists (select 1 from storage.objects o
                                       where o.bucket_id = 'feedback-screenshots' and o.name = b.name
                                         and coalesce(nullif(to_jsonb(o) ->> 'owner_id', ''), nullif(to_jsonb(o) ->> 'owner', ''))
                                             is distinct from $2)$q$
            into strict bound using bound, target::text;
    end if;
    shots := array(select distinct unnest(shots || bound));
    foreach shot in array shots loop
        if to_regprocedure('kova_private.tombstone_screenshot(text)') is not null then
            perform kova_private.tombstone_screenshot(shot);
        end if;
        insert into public.pending_screenshot_deletions (name) values (shot) on conflict (name) do nothing;
    end loop;
    perform set_config('request.jwt.claims', coalesce(saved_claims, ''), true),
            set_config('request.jwt.claim', coalesce(saved_claim, ''), true),
            set_config('request.jwt.claim.sub', coalesce(saved_sub, ''), true);
end;
$$;
revoke all on function kova_private.forget_account_feedback(uuid) from public, anon, authenticated;

-- A deletion that skips every RPC (Supabase Auth's admin API, the dashboard's Delete user, a service-role
-- script) used to leave the account's feedback behind with user_id nulled by the foreign key, message and
-- contact included. This trigger sweeps it in the same statement, before the row goes. The row is already
-- locked when a BEFORE trigger runs, so a feedback insert for the account (whose foreign-key check needs a
-- key-share lock on it) waits and then fails. On the RPC paths the sweep has already run and finds nothing
-- new. Runs as the owner, whoever deletes the user (supabase_auth_admin for Auth).
create or replace function kova_private.forget_deleted_account_feedback()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    perform kova_private.forget_account_feedback(old.id);
    return old;
end $$;
revoke all on function kova_private.forget_deleted_account_feedback() from public, anon, authenticated;
do $$ begin
    if to_regclass('auth.users') is not null then
        execute 'drop trigger if exists kova_forget_feedback on auth.users';
        execute 'create trigger kova_forget_feedback before delete on auth.users
                 for each row execute function kova_private.forget_deleted_account_feedback()';
    end if;
end $$;

-- Storage policy helpers (run as owner: the uploader cannot read feedback). They live in kova_policy, a schema
-- the Data API does not expose, so they are not callable as RPCs; the API roles have usage on it only so the
-- Storage policies, which run as the caller, can call them.
create schema if not exists kova_policy;
revoke all on schema kova_policy from public;
grant usage on schema kova_policy to anon, authenticated, service_role;
create or replace function kova_policy.feedback_screenshot_slot_open(object_name text)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
declare fid uuid;
begin
    if object_name is null or object_name !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$' then return false; end if;
    fid := left(object_name, 36)::uuid;
    -- Open while no feedback row has this id yet (the apps upload first), or for a retry of the same
    -- report within a day (the existing object then fails as a duplicate, as before).
    if exists (select 1 from public.feedback f where f.id = fid
               and (f.screenshot_path is distinct from object_name or f.created_at < now() - interval '1 day')) then
        return false;
    end if;
    if exists (select 1 from kova_private.screenshot_tombstones t where t.name = object_name) then return false; end if;
    return true;
end $$;
create or replace function kova_policy.feedback_screenshot_deletable(object_name text)
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from kova_private.screenshot_tombstones t where t.name = object_name)
         and not exists (select 1 from public.feedback f where f.screenshot_path = object_name) $$;
create or replace function kova_policy.feedback_screenshot_referenced(object_name text)
returns boolean language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.feedback f where f.screenshot_path = object_name) $$;

-- Feedback is filed through Tower's insert policy, whatever an earlier schema left. The iOS schema, applied
-- before 0027, installs its own "Anyone can send feedback" policy calling kova_policy.feedback_screenshot_
-- uploaded_by_caller(text); section 9 revokes execute on everything in kova_policy that is not on the reviewed
-- list, so that policy would refuse every signed-in report with a screenshot (42501). Every inherited insert
-- policy on public.feedback is dropped and replaced by this one, and the iOS helpers with it (uploaded_by_caller
-- and proven_anonymous; left behind, section 9 would name them for review on every apply). Same rules: a report
-- is filed as yourself or anonymously, and one attributed to an account names only a screenshot that account
-- owns: Storage records it as the uploader (owner_id, or the older owner), or the name is the report's own
-- '<id>.jpg' with no other uploader recorded. A report with no account names only its own '<id>.jpg',
-- uploaded signed out (no uploader recorded) with the digest of the one-use proof the insert carries in its
-- x-kova-screenshot-proof header: the bind trigger's own rule (kova_policy.feedback_screenshot_anonymous_proof).
-- feedback_screenshot_bind (a BEFORE trigger, so it runs before this check) already drops any other binding, so
-- a report never fails over its screenshot; the policy is the backstop, signed in or not, if that trigger is
-- ever missing or disabled.
create or replace function kova_policy.feedback_screenshot_owned_by_caller(object_name text, feedback_id uuid)
returns boolean language plpgsql stable security definer set search_path = ''
as $$
declare uploader text; stored boolean := false;
begin
    if auth.uid() is null or object_name is null then return false; end if;
    if to_regclass('storage.objects') is not null then
        execute $q$select true, kova_private.storage_owner(to_jsonb(o)) from storage.objects o
                    where o.bucket_id = 'feedback-screenshots' and o.name = $1$q$
            into stored, uploader using object_name;
    end if;
    if coalesce(stored, false) then return uploader is not distinct from auth.uid()::text; end if;
    return feedback_id is not null and object_name = lower(feedback_id::text) || '.jpg';
end $$;
revoke all on function kova_policy.feedback_screenshot_owned_by_caller(text, uuid) from public;
-- A report with no account: its own '<id>.jpg', stored with no uploader and the digest of this request's proof.
-- The same rule feedback_screenshot_bind applies (keep the two in step).
create or replace function kova_policy.feedback_screenshot_anonymous_proof(object_name text, feedback_id uuid)
returns boolean language plpgsql stable security definer set search_path = ''
as $$
declare proof text := kova_private.request_header('x-kova-screenshot-proof'); proven boolean := false;
begin
    if object_name is null or feedback_id is null or object_name <> lower(feedback_id::text) || '.jpg'
       or proof is null or proof !~ '^[0-9a-f]{32}$' or to_regclass('storage.objects') is null then
        return false;
    end if;
    execute $q$select exists (select 1 from storage.objects o
                where o.bucket_id = 'feedback-screenshots' and o.name = $1
                  and kova_private.storage_owner(to_jsonb(o)) is null
                  and to_jsonb(o) -> 'user_metadata' ->> 'kova_feedback_proof' = encode(sha256(convert_to($2, 'UTF8')), 'hex'))$q$
        into proven using object_name, proof;
    return coalesce(proven, false);
end $$;
revoke all on function kova_policy.feedback_screenshot_anonymous_proof(text, uuid) from public;
do $$ declare p record; begin
    -- Every inherited policy that governs inserts: insert-only ('a') and FOR ALL ('*'). A permissive FOR ALL
    -- policy left behind would be OR'ed with 0027's and could let a report bind someone else's screenshot.
    -- A FOR ALL policy may also have granted reads, updates or deletes, which go with it: each one is named.
    for p in select polname, polcmd from pg_policy where polrelid = 'public.feedback'::regclass and polcmd in ('a', '*') loop
        execute format('drop policy %I on public.feedback', p.polname);
        if p.polcmd = '*' then
            raise warning 'Dropped FOR ALL policy % on public.feedback (0027 replaces its inserts; recreate any select, update or delete rule it carried as its own policy)', quote_ident(p.polname);
        end if;
    end loop;
end $$;
create policy "Anyone can send feedback" on public.feedback for insert to anon, authenticated
    with check ((user_id is null or user_id = (select auth.uid()))
                and (screenshot_path is null
                     or (user_id is not null and kova_policy.feedback_screenshot_owned_by_caller(screenshot_path, id))
                     or (user_id is null and kova_policy.feedback_screenshot_anonymous_proof(screenshot_path, id))));
-- The iOS helpers, once no policy uses them (one still in use is left, revoked, and named by section 9).
do $$ declare sig text; f regprocedure; begin
    foreach sig in array array['kova_policy.feedback_screenshot_uploaded_by_caller(text)',
                               'kova_policy.feedback_screenshot_proven_anonymous(text,uuid)'] loop
        f := to_regprocedure(sig);
        if f is not null and not exists (select 1 from pg_depend d where d.refclassid = 'pg_proc'::regclass and d.refobjid = f) then
            execute format('drop function %s', f);
        end if;
    end loop;
end $$;

-- The Storage API probes RLS in a rolled-back transaction and writes the actual object later.
-- Enforce at the object write too, where the quota record commits with the object. Keep the hit
-- for a full day even if the screenshot is deleted before then.
create table if not exists kova_private.screenshot_uploads (
    object_id uuid primary key,
    uploaded_at timestamptz not null,
    owner_id uuid,
    caller_key text
);
-- Which ceiling an upload counted against: 'anon' (signed out), 'new' (account under 24 hours old) or 'auth'.
-- Rows without one (counted before this column) are 'anon' or 'auth' by owner_id.
alter table kova_private.screenshot_uploads add column if not exists pool text;
revoke all on kova_private.screenshot_uploads from public, anon, authenticated;
create or replace function kova_private.guard_screenshot_upload()
returns trigger language plpgsql volatile security definer set search_path = ''
as $$
declare uploaded timestamptz; caller text; hourly integer; daily integer; personal integer; upload_pool text;
        uploader text := kova_private.storage_owner(to_jsonb(new)); uploader_id uuid;
begin
    begin uploader_id := uploader::uuid; exception when others then uploader_id := null; end;
    perform kova_private.lock_screenshot(new.name);
    if not kova_policy.feedback_screenshot_slot_open(new.name) then
        raise exception 'Screenshot upload is closed' using errcode = '42501';
    end if;
    perform pg_advisory_xact_lock(hashtextextended('kova-screenshot-uploads', 0));
    uploaded := clock_timestamp();
    caller := case when uploader is not null then 'u:' || uploader
                   when auth.uid() is null then kova_private.client_key() end;
    -- Three ceilings that never use up each other: signed out (which, without a trusted IP header, cannot be told
    -- apart), accounts under a day old (cheap to make in bulk), and established accounts.
    upload_pool := case when uploader is null then 'anon'
                 when exists (select 1 from auth.users a where a.id = uploader_id and a.created_at > uploaded - interval '24 hours') then 'new'
                 else 'auth' end;
    delete from kova_private.screenshot_uploads u where u.uploaded_at <= uploaded - interval '1 day';
    select count(*), count(*) filter (where u.uploaded_at > uploaded - interval '1 hour')
      into daily, hourly
      from kova_private.screenshot_uploads u
     where coalesce(u.pool, case when u.owner_id is null then 'anon' else 'auth' end) = upload_pool;
    -- The caller's own hourly allowance spans pools: an account turning a day old mid-hour gets no second one.
    select count(*) into personal from kova_private.screenshot_uploads u
     where u.caller_key = caller and u.uploaded_at > uploaded - interval '1 hour';
    if (upload_pool = 'auth' and (daily >= 300 or hourly >= 60))
       or (upload_pool = 'new' and (daily >= 60 or hourly >= 20))
       or (upload_pool = 'anon' and (daily >= 150 or hourly >= 30))
       or personal >= 10 then
        raise exception 'Screenshot upload limit reached' using errcode = '42501';
    end if;
    -- owner_id null marks a signed-out upload. A non-uuid owner (never written by Storage for an end user) is kept
    -- in caller_key and counted as signed in with a placeholder id.
    insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id, caller_key, pool)
    values (new.id, uploaded, case when uploader is null then null else coalesce(uploader_id, '00000000-0000-0000-0000-000000000000'::uuid) end, caller, upload_pool);
    return new;
end $$;

do $$ begin
    if to_regclass('storage.buckets') is not null then
        update storage.buckets set public = false, file_size_limit = 5242880, allowed_mime_types = array['image/jpeg']
         where id = 'feedback-screenshots';
    end if;
    if to_regclass('storage.objects') is not null then
        -- Count recent legacy uploads once. The object id makes reapplying safe.
        insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id, caller_key)
        select o.id, o.created_at,
               case when kova_private.storage_owner(to_jsonb(o)) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                    then kova_private.storage_owner(to_jsonb(o))::uuid end,
               'u:' || kova_private.storage_owner(to_jsonb(o)) from storage.objects o
         where o.bucket_id = 'feedback-screenshots' and o.created_at > clock_timestamp() - interval '1 day'
        on conflict (object_id) do nothing;
        execute $t$create or replace trigger kova_screenshot_upload after insert on storage.objects
                   for each row when (new.bucket_id = 'feedback-screenshots')
                   execute function kova_private.guard_screenshot_upload()$t$;
        -- The iOS schema's stand-alone upload limit (applied before 0027, it found no Tower gate and installed
        -- it). Tower's quota above replaces it, as the iOS schema itself does when Tower's gate is present; left
        -- behind it would count every upload twice, and come back into force after the rollback.
        -- Dropped through its iOS function (nothing else uses it) as the rollback drops 0027's own, so no ownership
        -- of the managed Storage table is needed; the iOS schema re-creates the function, never the trigger, once
        -- Tower's gate is here. The plain drop covers a trigger of that name on any other function.
        if to_regprocedure('kova_private.limit_feedback_screenshot_uploads()') is not null
           and not exists (select 1 from pg_trigger t where t.tgfoid = to_regprocedure('kova_private.limit_feedback_screenshot_uploads()')
                             and not (t.tgrelid = 'storage.objects'::regclass and t.tgname = 'kova_limit_screenshot_uploads')) then
            drop function kova_private.limit_feedback_screenshot_uploads() cascade;
        end if;
        execute 'drop trigger if exists kova_limit_screenshot_uploads on storage.objects';
        -- Existing admin reads stay available for attached screenshots and for completed cleanup.
        -- Pending object names and metadata are private even from Tower.
        execute 'drop policy if exists "Kova screenshot visibility" on storage.objects';
        execute $p$create policy "Kova screenshot visibility" on storage.objects as restrictive for select to authenticated
                   using (bucket_id <> 'feedback-screenshots' or kova_policy.feedback_screenshot_referenced(name)
                          or ((select public.admin_can_write()) and kova_policy.feedback_screenshot_deletable(name)))$p$;
        execute 'drop policy if exists "Anyone can upload feedback screenshots" on storage.objects';
        execute $p$create policy "Anyone can upload feedback screenshots" on storage.objects for insert to anon, authenticated
                   with check (bucket_id = 'feedback-screenshots' and kova_policy.feedback_screenshot_slot_open(name))$p$;
        execute 'drop policy if exists "Admins delete feedback screenshots" on storage.objects';
        execute $p$create policy "Admins delete feedback screenshots" on storage.objects for delete to authenticated
                   using (bucket_id = 'feedback-screenshots' and (select public.admin_can_write()) and kova_policy.feedback_screenshot_deletable(name))$p$;
    end if;
end $$;
-- Earlier revisions kept these helpers in public (callable as RPCs). No policy uses those any more.
drop function if exists public.feedback_screenshot_slot_open(text);
drop function if exists public.feedback_screenshot_deletable(text);
drop function if exists public.feedback_screenshot_referenced(text);

-- Screenshots no feedback row points at, older than a day. Called daily by tower-digest (service role),
-- which removes them through the Storage API.
drop function if exists public.storage_orphan_screenshots(integer);
create or replace function public.storage_orphan_screenshots(max_rows integer default 500)
returns setof text language plpgsql volatile security definer set search_path = ''
as $$
declare n text;
begin
    if to_regclass('storage.objects') is null then return; end if;
    delete from kova_private.screenshot_tombstones where at < now() - interval '90 days';
    for n in execute
        'select o.name::text from storage.objects o
          where o.bucket_id = ''feedback-screenshots'' and o.created_at < now() - interval ''1 day''
            and not exists (select 1 from public.feedback f where f.screenshot_path = o.name)
          order by o.created_at limit $1' using least(greatest(max_rows, 1), 1000) loop
        -- Claimed under the same lock a binding takes: from here on the name cannot be bound or re-uploaded.
        if kova_private.tombstone_screenshot(n) then return next n; end if;
    end loop;
end $$;

-- ===========================================================================================
-- 5. client_errors: bounded, attributed only to the caller, rate limited (silently dropped when over)
-- ===========================================================================================
create or replace function public.client_errors_guard()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if not kova_private.from_api() then return new; end if;
    new.created_at := now();
    if not kova_private.enforce('client_error', 30, interval '1 hour', 20000, true) then return null; end if;
    return new;
end $$;

do $$ begin
    if to_regclass('public.client_errors') is not null then
        execute 'drop policy if exists "Anyone can file an error report" on public.client_errors';
        execute $p$create policy "Anyone can file an error report" on public.client_errors for insert to anon, authenticated
            with check (char_length(message) between 1 and 2000 and (stack is null or char_length(stack) <= 8000)
                        and (url is null or char_length(url) <= 2000) and (user_agent is null or char_length(user_agent) <= 500)
                        and app in ('web', 'ios', 'android') and (user_id is null or user_id = (select auth.uid())))$p$;
        execute 'revoke all on public.client_errors from anon, authenticated';
        execute 'grant insert (app, message, stack, url, user_agent, user_id) on public.client_errors to anon, authenticated';
        execute 'grant select on public.client_errors to authenticated';  -- "Admins read error reports" policy still decides
        execute 'drop trigger if exists client_errors_guard on public.client_errors';
        execute 'create trigger client_errors_guard before insert on public.client_errors for each row execute function public.client_errors_guard()';
    end if;
end $$;

-- ===========================================================================================
-- 6. Push notifications
-- ===========================================================================================
do $$ begin
    if to_regclass('public.push_subscriptions') is not null then
        delete from public.push_subscriptions s where not exists (select 1 from public.admin_users a where a.user_id = s.user_id);
        alter table public.push_subscriptions drop constraint if exists push_subscriptions_admin_fk;
        alter table public.push_subscriptions add constraint push_subscriptions_admin_fk
            foreign key (user_id) references public.admin_users (user_id) on delete cascade;
        delete from public.push_subscriptions where endpoint !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)+push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)(:443)?/';
        alter table public.push_subscriptions drop constraint if exists push_subscriptions_endpoint_host;
        alter table public.push_subscriptions add constraint push_subscriptions_endpoint_host
            check (endpoint ~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)+push\.apple\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)+notify\.windows\.com)(:443)?/');
    end if;
end $$;

-- The service checks the current subscription, admin membership, ban and topic before each send.
create or replace function public.push_recipient_now(subscription uuid, topic text default null)
returns json language plpgsql stable security definer set search_path = ''
as $$ begin
    if auth.role() is distinct from 'service_role' then raise exception 'Service role only' using errcode = '42501'; end if;
    return (select json_build_object('id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth)
              from public.push_subscriptions s join public.admin_users a on a.user_id = s.user_id
              join auth.users u on u.id = a.user_id
             where s.id = subscription and (topic is null or topic = any(s.topics))
               and (u.banned_until is null or u.banned_until <= now()));
end $$;

create table if not exists kova_private.push_throttle (
    event text primary key,
    last_sent_at timestamptz,
    suppressed integer not null default 0
);
revoke all on kova_private.push_throttle from public, anon, authenticated;

-- A Vault secret by name, or null (Vault missing, or no such secret).
create or replace function kova_private.vault_secret(secret_name text)
returns text language plpgsql stable security definer set search_path = ''
as $$
declare v text;
begin
    if to_regclass('vault.decrypted_secrets') is null then return null; end if;
    execute 'select decrypted_secret from vault.decrypted_secrets where name = $1 limit 1' into v using secret_name;
    return v;
exception when others then
    return null;
end $$;

create or replace function kova_private.tower_push(event text, title text, body text, url text)
returns void language plpgsql security definer set search_path = ''
as $$
declare u text; s text; k text;
begin
    select value into u from kova_private.settings where key = 'push_url';
    s := coalesce(kova_private.vault_secret('tower_push_secret'), (select value from kova_private.settings where key = 'push_secret'));
    select value into k from kova_private.settings where key = 'anon_key';
    if u is null or s is null or k is null then return; end if;
    perform net.http_post(
        url := u,
        body := jsonb_build_object('event', event, 'title', left(title, 120), 'body', left(body, 240), 'url', url),
        headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || k, 'x-tower-secret', s),
        timeout_milliseconds := 5000);
exception when others then
    return;  -- never block the insert
end $$;

-- At most one push per event type per minute; events inside the minute are counted into the next push.
-- Generic text: no message content or e-mail domain leaves the database through a push service.
create or replace function kova_private.tower_push_event(event text, url text)
returns void language plpgsql security definer set search_path = ''
as $$
declare t record; n integer;
begin
    insert into kova_private.push_throttle (event) values (tower_push_event.event) on conflict do nothing;
    select * into t from kova_private.push_throttle p where p.event = tower_push_event.event for update;
    if t.last_sent_at is not null and t.last_sent_at > now() - interval '1 minute' then
        update kova_private.push_throttle p set suppressed = p.suppressed + 1 where p.event = tower_push_event.event;
        return;
    end if;
    n := t.suppressed + 1;
    update kova_private.push_throttle p set last_sent_at = now(), suppressed = 0 where p.event = tower_push_event.event;
    perform kova_private.tower_push(tower_push_event.event,
        case tower_push_event.event when 'feedback' then 'New feedback' else 'New Kova account' end,
        case when n > 1 then n || ' new since the last notification. Open Tower to review.' else 'Open Tower to review.' end,
        case when n > 1 then case tower_push_event.event when 'feedback' then '/#/feedback?status=new' else '/#/users' end else tower_push_event.url end);
exception when others then
    return;
end $$;

create or replace function kova_private.push_on_feedback()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    perform kova_private.tower_push_event('feedback', '/#/feedback/' || new.id::text);
    return new;
end $$;
create or replace function kova_private.push_on_signup()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    perform kova_private.tower_push_event('signups', '/#/users/' || new.id::text);
    return new;
end $$;
drop trigger if exists tower_push on public.feedback;
create trigger tower_push after insert on public.feedback for each row execute function kova_private.push_on_feedback();
create or replace trigger tower_push after insert on auth.users for each row execute function kova_private.push_on_signup();

-- ===========================================================================================
-- 7. Roles
-- ===========================================================================================
alter table public.admin_users alter column role set default 'viewer';

-- Kova always keeps an owner: no role change, revocation or account deletion (including the cascade from
-- auth.users) may remove the last one. Checked per statement, after the change.
create or replace function kova_private.keep_an_owner()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    if not exists (select 1 from old_rows o where o.role = 'owner') then return null; end if;
    -- One owner change at a time. The check below runs after the lock with a fresh snapshot (read committed),
    -- so two owners removing themselves at once cannot both see the other one still there.
    perform pg_advisory_xact_lock(hashtextextended('kova-owners', 0));
    if not exists (select 1 from public.admin_users a where a.role = 'owner') then
        raise exception 'Kova needs at least one owner: make someone else an owner first' using errcode = '42501';
    end if;
    return null;
end $$;
drop trigger if exists keep_an_owner_update on public.admin_users;
create trigger keep_an_owner_update after update on public.admin_users referencing old table as old_rows
    for each statement execute function kova_private.keep_an_owner();
drop trigger if exists keep_an_owner_delete on public.admin_users;
create trigger keep_an_owner_delete after delete on public.admin_users referencing old table as old_rows
    for each statement execute function kova_private.keep_an_owner();

-- Internal: only the admin_* functions (running as owner) write the audit log.
create or replace function public.admin_log(action text, target_type text, target_id text, details jsonb default null)
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if auth.uid() is not null and not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    insert into public.admin_audit_log (actor, action, target_type, target_id, details)
    values (auth.uid(), action, target_type, target_id, details);
end $$;

create or replace function public.admin_sign_out_user(target uuid)
returns integer language plpgsql security definer set search_path = ''
as $$ declare n integer; begin
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    if target = auth.uid() then raise exception 'Use Sign out for your own account' using errcode = '42501'; end if;
    delete from auth.sessions where user_id = target;
    get diagnostics n = row_count;
    perform public.admin_log('user_signed_out', 'user', target::text, jsonb_build_object('sessions', n));
    return n;
end $$;

create or replace function public.admin_set_banned(target uuid, until_at timestamptz)
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if not public.admin_can_write() then raise exception 'Editors and owners only' using errcode = '42501'; end if;
    if target = auth.uid() then raise exception 'You cannot disable your own account' using errcode = '42501'; end if;
    if exists (select 1 from public.admin_users where user_id = target) and not public.admin_is_owner() then
        raise exception 'Only owners can act on another admin' using errcode = '42501'; end if;
    update auth.users set banned_until = until_at, updated_at = now() where id = target;
    if not found then raise exception 'User not found' using errcode = 'P0002'; end if;
    -- Disabling signs the account out everywhere in the same transaction (admin access checks the ban too).
    if until_at is not null and until_at > now() then
        delete from auth.sessions s where s.user_id = target;
        if to_regclass('public.push_subscriptions') is not null then
            delete from public.push_subscriptions s where s.user_id = target;
        end if;
    end if;
    perform public.admin_log(case when until_at is null then 'user_enabled' else 'user_disabled' end, 'user', target::text,
        case when until_at is null then null else jsonb_build_object('until', until_at) end);
end $$;

-- The audit trail keeps a deleted account's e-mail masked, not in full. The account's feedback (text, contact,
-- screenshots) is deleted with it, as on the app's own deletion paths, not left behind with user_id nulled.
create or replace function public.admin_delete_user(target uuid)
returns void language plpgsql security definer set search_path = ''
as $$ declare target_email text; n integer; begin
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    if target = auth.uid() then raise exception 'You cannot delete your own account from the console' using errcode = '42501'; end if;
    -- Lock the account before reading anything about it. A feedback insert for it (its foreign-key check takes a
    -- key-share lock on this row) waits until the deletion commits and then fails, so nothing filed during the
    -- sweep survives. Linking Sign in with Apple to it (the identity's foreign key takes the same key-share lock)
    -- waits for this lock too, and one that committed first is seen by the identity check below, so that check
    -- sees every identity the deletion removes.
    select email into target_email from auth.users where id = target for update;
    if not found then raise exception 'User not found' using errcode = 'P0002'; end if;
    -- Where the iOS delete-account function is installed, a Sign in with Apple account must go through it: it
    -- revokes Kova's Apple grant with the refresh token only the app's sign-in can supply. Tower has no token.
    if to_regprocedure('public.delete_account_queuing_revocation(uuid,uuid,text,text,text)') is not null
       and exists (select 1 from auth.identities where user_id = target and provider = 'apple') then
        raise exception 'This account signs in with Apple. Delete it from the app (Settings, Delete account), which also revokes Kova''s access to the Apple ID; Tower cannot revoke it.'
            using errcode = '42501';
    end if;
    select count(*) into n from public.feedback where user_id = target;
    perform public.admin_log('user_deleted', 'user', target::text, jsonb_build_object('email', kova_private.mask_email(target_email), 'feedback', n));
    perform kova_private.forget_account_feedback(target);
    delete from auth.users where id = target;
end $$;

-- Audit rows written before this migration kept a deleted account's e-mail in full, and every admin
-- (viewers included) can read the log. Mask them like new rows.
update public.admin_audit_log
   set details = jsonb_set(details, '{email}', to_jsonb(kova_private.mask_email(details ->> 'email')))
 where details ? 'email' and jsonb_typeof(details -> 'email') = 'string' and details ->> 'email' not like '%•••@%';

drop function if exists public.admin_grant(uuid);
create or replace function public.admin_grant(target uuid, new_role text default 'viewer')
returns void language plpgsql security definer set search_path = ''
as $$ begin
    perform pg_advisory_xact_lock(hashtextextended('kova-admin-mfa', 0));
    if not public.admin_is_owner() then raise exception 'Owners only' using errcode = '42501'; end if;
    if new_role not in ('owner', 'editor', 'viewer') then raise exception 'Unknown role' using errcode = '22023'; end if;
    if not exists (select 1 from auth.users where id = target) then raise exception 'User not found' using errcode = 'P0002'; end if;
    insert into public.admin_users (user_id, role) values (target, new_role)
        on conflict (user_id) do update set role = excluded.role;
    perform public.admin_log('admin_granted', 'user', target::text, jsonb_build_object('role', new_role));
end $$;

-- Reading the cached county mileage is for every admin; forcing the expensive recompute is not.
create or replace function public.admin_speed_limit_counties(refresh boolean default false)
returns json language plpgsql volatile security definer set search_path = ''
as $$
declare c record; v json;
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    if refresh and not public.admin_can_write() then raise exception 'Editors and owners only' using errcode = '42501'; end if;
    select * into c from kova_private.admin_cache where key = 'speed_limit_counties';
    if found and not refresh and c.computed_at > now() - interval '6 hours' then
        return json_build_object('computed_at', c.computed_at, 'rows', c.value);
    end if;
    select coalesce(json_agg(x order by x.region, x.miles desc), '[]'::json) into v from (
        select s.region, coalesce(s.county, '—') as county, count(*) as segments, round(sum(l.miles)::numeric, 1) as miles,
               string_agg(distinct s.source, ', ') as sources,
               min(s.mph) as min_mph, max(s.mph) as max_mph, round(avg(s.mph))::int as avg_mph,
               count(*) filter (where s.mph >= 55) as highway_segments
          from public.speed_limit_segments s
          cross join lateral (
              select coalesce(sum(3958.8 * 2 * asin(sqrt(least(1,
                         power(sin(radians(lat - plat) / 2), 2) + cos(radians(plat)) * cos(radians(lat)) * power(sin(radians(lon - plon) / 2), 2))))), 0) as miles
                from (select (e.p->>0)::float8 as lon, (e.p->>1)::float8 as lat,
                             lag((e.p->>0)::float8) over (order by e.i) as plon, lag((e.p->>1)::float8) over (order by e.i) as plat
                        from jsonb_array_elements(s.path) with ordinality e(p, i)) pts
               where plat is not null) l
         group by s.region, coalesce(s.county, '—')) x;
    insert into kova_private.admin_cache (key, value, computed_at) values ('speed_limit_counties', v, now())
        on conflict (key) do update set value = excluded.value, computed_at = excluded.computed_at;
    return json_build_object('computed_at', now(), 'rows', v);
end $$;

-- Synced places are for editors and owners (support), not viewers.
drop policy if exists "Admins read" on public.sync_snapshots;
create policy "Admins read" on public.sync_snapshots for select to authenticated using ((select public.admin_can_write()));

-- ---- Admin reads with e-mail addresses and phone numbers masked for viewers ----------------------
create or replace function public.admin_user_overview()
returns table (
    user_id uuid, email text, display_name text, created_at timestamptz, last_sign_in_at timestamptz,
    provider text, reports_count bigint, feedback_count bigint, has_sync boolean, sync_updated_at timestamptz,
    favorites_count integer, recents_count integer, banned_until timestamptz, is_admin boolean
)
language plpgsql stable security definer set search_path = ''
as $$ declare pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query
        select u.id, kova_private.email_for(u.email::text, pii),
            coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name')::text,
            u.created_at, u.last_sign_in_at,
            u.raw_app_meta_data->>'provider', coalesce(r.n, 0::bigint), coalesce(f.n, 0::bigint),
            s.user_id is not null, s.updated_at,
            case when jsonb_typeof(s.favorites) = 'array' then jsonb_array_length(s.favorites) end,
            case when jsonb_typeof(s.recents) = 'array' then jsonb_array_length(s.recents) end,
            u.banned_until, a.user_id is not null
        from auth.users u
        left join (select t.user_id, count(*) n from kova_private.traffic_reports t group by t.user_id) r on r.user_id = u.id
        left join (select t.user_id, count(*) n from public.feedback t group by t.user_id) f on f.user_id = u.id
        left join public.sync_snapshots s on s.user_id = u.id
        left join public.admin_users a on a.user_id = u.id;
end $$;

create or replace function public.admin_users_page(search text default null, filter text default null,
    ascending boolean default false, page_size integer default 100, page_offset integer default 0)
returns table (
    user_id uuid, email text, display_name text, created_at timestamptz, last_sign_in_at timestamptz,
    provider text, reports_count bigint, feedback_count bigint, has_sync boolean, sync_updated_at timestamptz,
    favorites_count integer, recents_count integer, banned_until timestamptz, is_admin boolean
)
language plpgsql stable security definer set search_path = ''
as $$
declare pattern text := case when coalesce(trim(search), '') = '' then null
    else '%' || replace(replace(replace(trim(search), '\', '\\'), '%', '\%'), '_', '\_') || '%' end;
    pii boolean := public.admin_can_write();
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query
    with page as (
        select u.id, u.email::text as email, coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name')::text as display_name,
               u.created_at, u.last_sign_in_at, u.raw_app_meta_data->>'provider' as provider, u.banned_until
        from auth.users u
        where (pattern is null or (pii and u.email ilike pattern) or coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name') ilike pattern
               or u.id::text ilike pattern)
          and (filter is distinct from 'admins' or exists (select 1 from public.admin_users a where a.user_id = u.id))
          and (filter is distinct from 'disabled' or u.banned_until > now())
          and (filter is distinct from 'sync' or exists (select 1 from public.sync_snapshots s where s.user_id = u.id))
          and (filter is distinct from 'reporters' or exists (select 1 from kova_private.traffic_reports t where t.user_id = u.id))
        order by case when ascending then u.last_sign_in_at end asc nulls last,
                 case when not ascending then u.last_sign_in_at end desc nulls last, u.id
        limit least(greatest(page_size, 1), 200) offset greatest(page_offset, 0)
    )
    select p.id, kova_private.email_for(p.email, pii), p.display_name, p.created_at, p.last_sign_in_at, p.provider,
        (select count(*) from kova_private.traffic_reports t where t.user_id = p.id),
        (select count(*) from public.feedback f where f.user_id = p.id),
        s.user_id is not null, s.updated_at,
        case when jsonb_typeof(s.favorites) = 'array' then jsonb_array_length(s.favorites) end,
        case when jsonb_typeof(s.recents) = 'array' then jsonb_array_length(s.recents) end,
        p.banned_until, a.user_id is not null
    from page p
    left join public.sync_snapshots s on s.user_id = p.id
    left join public.admin_users a on a.user_id = p.id
    order by case when ascending then p.last_sign_in_at end asc nulls last,
             case when not ascending then p.last_sign_in_at end desc nulls last, p.id;
end $$;

create or replace function public.admin_user_detail(target uuid)
returns json language plpgsql stable security definer set search_path = ''
as $$ declare result json; pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    select json_build_object(
        'user_id', u.id, 'email', kova_private.email_for(u.email::text, pii), 'phone', case when pii then u.phone::text end,
        'pii', pii,
        'display_name', coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name'),
        'avatar_url', u.raw_user_meta_data->>'avatar_url',
        'created_at', u.created_at, 'last_sign_in_at', u.last_sign_in_at, 'updated_at', u.updated_at,
        'email_confirmed_at', u.email_confirmed_at, 'banned_until', u.banned_until,
        'provider', u.raw_app_meta_data->>'provider', 'providers', u.raw_app_meta_data->'providers',
        'is_admin', exists (select 1 from public.admin_users a where a.user_id = u.id),
        'identities', (select coalesce(json_agg(json_build_object('provider', i.provider, 'created_at', i.created_at, 'last_sign_in_at', i.last_sign_in_at) order by i.created_at), '[]'::json)
                       from auth.identities i where i.user_id = u.id),
        'reports_count', (select count(*) from kova_private.traffic_reports t where t.user_id = u.id),
        'feedback_count', (select count(*) from public.feedback f where f.user_id = u.id),
        'sync', (select json_build_object('updated_at', s.updated_at,
                    'favorites_count', case when jsonb_typeof(s.favorites) = 'array' then jsonb_array_length(s.favorites) end,
                    'recents_count', case when jsonb_typeof(s.recents) = 'array' then jsonb_array_length(s.recents) end)
                 from public.sync_snapshots s where s.user_id = u.id))
    into result from auth.users u where u.id = target;
    return result;
end $$;

create or replace function public.admin_search(q text)
returns json language plpgsql stable security definer set search_path = ''
as $$ declare pattern text; pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    pattern := '%' || replace(replace(replace(trim(q), '\', '\\'), '%', '\%'), '_', '\_') || '%';
    return json_build_object(
        'users', (select coalesce(json_agg(x), '[]'::json) from (
            select u.id as user_id, kova_private.email_for(u.email::text, pii) as email,
                   coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name') as display_name, u.last_sign_in_at
            from auth.users u
            where (pii and u.email ilike pattern) or u.id::text ilike pattern or coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name') ilike pattern
            order by u.last_sign_in_at desc nulls last limit 10) x),
        'feedback', (select coalesce(json_agg(x), '[]'::json) from (
            select f.id, f.kind, f.status, f.created_at, left(f.message, 160) as message,
                   case when pii then f.contact when f.contact is null then null else kova_private.mask_email(f.contact) end as contact
            from public.feedback f where f.message ilike pattern or (pii and f.contact ilike pattern) or f.admin_note ilike pattern or f.id::text ilike pattern
            order by f.created_at desc limit 10) x),
        'venues', (select coalesce(json_agg(x), '[]'::json) from (
            select v.short_name, v.name, v.kind, v.enabled from public.venues v
            where v.short_name ilike pattern or v.name ilike pattern order by v.short_name limit 10) x),
        'feeds', (select coalesce(json_agg(x), '[]'::json) from (
            select i.url, i.name, i.state, i.enabled from public.incident_feeds i
            where i.name ilike pattern or i.url ilike pattern or i.state ilike pattern order by i.state limit 10) x),
        'notes', (select coalesce(json_agg(x), '[]'::json) from (
            select n.id, n.target_type, n.target_id, left(n.body, 160) as body, n.created_at from public.admin_notes n
            where n.body ilike pattern order by n.created_at desc limit 10) x),
        'tags', (select coalesce(json_agg(x), '[]'::json) from (
            select t.target_type, t.target_id, t.tag from public.admin_tags t
            where t.tag ilike pattern order by t.tag limit 20) x));
end $$;

create or replace function public.admin_activity(before_at timestamptz default null, page_size integer default 50, kinds text[] default null)
returns table (at timestamptz, type text, actor uuid, target_type text, target_id text, summary text, details jsonb)
language plpgsql stable security definer set search_path = ''
as $$
declare n integer := least(greatest(page_size, 1), 200); pii boolean := public.admin_can_write();
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query
    select e.at, e.type, e.actor, e.target_type, e.target_id, e.summary, e.details from (
        (select u.created_at as at, 'signup'::text as type, u.id as actor, 'user'::text as target_type, u.id::text as target_id,
                coalesce(kova_private.email_for(u.email::text, pii), 'New account')::text as summary, jsonb_build_object('provider', u.raw_app_meta_data->>'provider') as details
         from auth.users u
         where (kinds is null or 'signup' = any(kinds)) and (before_at is null or u.created_at < before_at)
         order by u.created_at desc limit n)
        union all
        (select u.last_sign_in_at, 'signin', u.id, 'user', u.id::text, coalesce(kova_private.email_for(u.email::text, pii), u.id::text)::text, null::jsonb
         from auth.users u
         where (kinds is null or 'signin' = any(kinds)) and u.last_sign_in_at is not null and u.last_sign_in_at <> u.created_at
           and (before_at is null or u.last_sign_in_at < before_at)
         order by u.last_sign_in_at desc limit n)
        union all
        (select t.created_at, 'report', t.user_id, 'report', t.id::text, t.kind::text, jsonb_build_object('latitude', t.latitude, 'longitude', t.longitude)
         from kova_private.traffic_reports t
         where (kinds is null or 'report' = any(kinds)) and (before_at is null or t.created_at < before_at)
         order by t.created_at desc limit n)
        union all
        (select f.created_at, 'feedback', f.user_id, 'feedback', f.id::text, (f.kind || ': ' || left(f.message, 120))::text, jsonb_build_object('status', f.status)
         from public.feedback f
         where (kinds is null or 'feedback' = any(kinds)) and (before_at is null or f.created_at < before_at)
         order by f.created_at desc limit n)
        union all
        (select l.at, l.action, l.actor, l.target_type, l.target_id, l.action::text,
                case when pii or l.details is null then l.details else l.details - 'email' end
         from public.admin_audit_log l
         where (kinds is null or l.action = any(kinds)) and (before_at is null or l.at < before_at)
         order by l.at desc limit n)
    ) e
    where e.at is not null
    order by e.at desc limit n;
end $$;

create or replace function public.admin_user_labels(ids uuid[])
returns table (user_id uuid, email text, display_name text)
language plpgsql stable security definer set search_path = ''
as $$ declare pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query select u.id, kova_private.email_for(u.email::text, pii), coalesce(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name')::text
        from auth.users u where u.id = any(ids[1:1000]);
end $$;

drop function if exists public.admin_list();
create function public.admin_list()
returns table (user_id uuid, email text, added_at timestamptz, last_sign_in_at timestamptz, role text, digest boolean)
language plpgsql stable security definer set search_path = ''
as $$ declare pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query select a.user_id, kova_private.email_for(u.email::text, pii), a.added_at, u.last_sign_in_at, a.role, a.digest
        from public.admin_users a left join auth.users u on u.id = a.user_id order by a.added_at;
end $$;

create or replace function public.admin_messages()
returns table (id uuid, audience text, user_id uuid, email text, title text, body text, level text, url text,
    starts_at timestamptz, ends_at timestamptz, active boolean, created_at timestamptz, created_by uuid, reads bigint)
language plpgsql stable security definer set search_path = ''
as $$ declare pii boolean := public.admin_can_write(); begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    return query select m.id, m.audience, m.user_id, kova_private.email_for(u.email::text, pii), m.title, m.body, m.level, m.url, m.starts_at, m.ends_at,
        m.active, m.created_at, m.created_by, (select count(*) from public.app_message_reads r where r.message_id = m.id)
        from public.app_messages m left join auth.users u on u.id = m.user_id order by m.created_at desc limit 200;
end $$;

drop function if exists public.admin_digest(timestamptz);
-- The mailer uses the masked service-role call: just aggregate statistics and recipient IDs.
-- Only Tower's authenticated views return report details, with the caller's role checked there.
create or replace function public.admin_digest(since timestamptz default now() - interval '24 hours', masked boolean default false)
returns json language plpgsql stable security definer set search_path = ''
as $$ declare pii boolean; svc boolean := auth.role() is not distinct from 'service_role'; begin
    if not svc and not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    pii := (svc or public.admin_can_write()) and not masked;
    return json_build_object(
        'since', since, 'until', now(),
        'signups', (select count(*) from auth.users where created_at >= since),
        'signups_list', case when not svc then (select coalesce(json_agg(x), '[]'::json) from (select kova_private.email_for(email::text, pii) as email, created_at, raw_app_meta_data->>'provider' as provider from auth.users where created_at >= since order by created_at desc limit 20) x) end,
        'active_users', (select count(*) from auth.users where last_sign_in_at >= since),
        'total_users', (select count(*) from auth.users),
        'reports', (select count(*) from kova_private.traffic_reports where created_at >= since),
        'reports_by_kind', (select coalesce(json_object_agg(kind, n), '{}'::json) from (select kind, count(*) n from kova_private.traffic_reports where created_at >= since group by kind) x),
        'feedback', (select count(*) from public.feedback where created_at >= since),
        'feedback_new_total', (select count(*) from public.feedback where status = 'new'),
        'feedback_list', case when not svc then (select coalesce(json_agg(x), '[]'::json) from (select id, kind, left(message, 280) as message,
                              case when pii then contact when contact is null then null when contact like '%@%' then kova_private.mask_email(contact) else '•••' end as contact, created_at
                              from public.feedback where created_at >= since order by created_at desc limit 20) x) end,
        'admin_actions', (select count(*) from public.admin_audit_log where at >= since),
        'recipients', case when not svc then (select coalesce(json_agg(kova_private.email_for(u.email::text, pii)), '[]'::json)
                         from public.admin_users a join auth.users u on u.id = a.user_id where a.digest and u.email is not null) end,
        'recipient_list', case when svc then (select coalesce(json_agg(json_build_object('user_id', a.user_id)), '[]'::json)
                              from public.admin_users a join auth.users u on u.id = a.user_id
                             where a.digest and u.email is not null and u.email_confirmed_at is not null
                               and (u.banned_until is null or u.banned_until <= now())) end);
end $$;

-- Resolve the current confirmed address of a still-eligible recipient immediately before mail dispatch.
create or replace function public.digest_recipient_now(target uuid)
returns json language plpgsql stable security definer set search_path = ''
as $$ begin
    if auth.role() is distinct from 'service_role' then raise exception 'Service role only' using errcode = '42501'; end if;
    return (select json_build_object('email', u.email)
              from public.admin_users a join auth.users u on u.id = a.user_id
             where a.user_id = target and a.digest and u.email is not null and u.email_confirmed_at is not null
               and (u.banned_until is null or u.banned_until <= now()));
end $$;

-- Clearing an error group goes through an audited, editors-only function (0023's, by the exact report ids
-- Tower showed). Databases without 0022/0023 get the same function here, so Tower never needs a direct delete
-- on client_errors (which section 9 revokes).
do $$ begin
    if to_regclass('public.client_errors') is not null and to_regprocedure('public.admin_clear_error_group(text, text, bigint[])') is null then
        execute $fn$
        create function public.admin_clear_error_group(app text, message text, ids bigint[])
        returns integer language plpgsql security definer set search_path = ''
        as $body$
        declare n integer;
        begin
            if not public.admin_can_write() then raise exception 'Editors only' using errcode = '42501'; end if;
            if ids is null or cardinality(ids) = 0 then return 0; end if;
            if cardinality(ids) > 20000 then raise exception 'Too many reports in one clear (%); narrow the window', cardinality(ids) using errcode = '22023'; end if;
            delete from public.client_errors e
             where e.id = any(admin_clear_error_group.ids)
               and e.app is not distinct from admin_clear_error_group.app
               and left(e.message, 300) is not distinct from admin_clear_error_group.message;
            get diagnostics n = row_count;
            insert into public.admin_audit_log (actor, action, target_type, target_id, details)
            values (auth.uid(), 'client_errors_cleared', 'client_error', left(coalesce(admin_clear_error_group.app, '?') || ':' || coalesce(admin_clear_error_group.message, ''), 200),
                    jsonb_build_object('count', n, 'requested', cardinality(admin_clear_error_group.ids)));
            return n;
        end $body$
        $fn$;
    end if;
end $$;

-- ===========================================================================================
-- 8. App-facing functions: bounded inputs, rate limits, pinned search_path
-- ===========================================================================================
-- All of an analytics request's counters commit together. A rejected request cannot allocate
-- rate rows, including new per-caller keys after the shared allowance has been exhausted.
create or replace function kova_private.admit_analytics(scope text, install uuid, daily_limit integer, cells integer default 0)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
declare caller text := kova_private.client_key();
begin
    if (caller is not null and not kova_private.take(scope || ':' || caller, 60, interval '1 hour'))
       -- Per install and caller class: signed-out calls naming an install cannot use up its signed-in allowance.
       or (install is not null and not kova_private.take(scope || ':install:' || kova_private.caller_class() || ':' || install::text, 30, interval '1 hour'))
       or not kova_private.take(kova_private.global_key(scope), daily_limit, interval '1 day')
       or not kova_private.take_n(kova_private.global_key(scope || ':cells'), cells, 5000000, interval '1 day') then
        raise exception 'Analytics allowance reached' using errcode = 'PT429';
    end if;
    return true;
exception when sqlstate 'PT429' then return false;
end $$;

-- Check-ins. Never moves an install that belongs to one account onto another; rate limited (silently).
-- One install's binding (report_client) and coverage writes (report_coverage) are serialized on its id.
create or replace function kova_private.lock_install(id uuid)
returns void language sql volatile set search_path = ''
as $$ select pg_advisory_xact_lock(hashtextextended('kova-install:' || id::text, 0)) $$;
revoke all on function kova_private.lock_install(uuid) from public, anon, authenticated;

create or replace function public.report_client(install_id uuid, platform text, app_version text, build text default null,
                                                os_version text default null, channel text default null, config_keys text[] default null)
returns void language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare ch text := case when lower(report_client.channel) in ('production', 'beta', 'test', 'dev') then lower(report_client.channel) else 'production' end;
        keys text[]; uid uuid := auth.uid(); bound uuid; known uuid;
begin
    if report_client.install_id is null then raise exception 'install_id is required' using errcode = '22023'; end if;
    if report_client.platform is null or report_client.platform not in ('ios', 'android', 'web') then raise exception 'Unknown platform' using errcode = '22023'; end if;
    if report_client.app_version is null or char_length(trim(report_client.app_version)) = 0 then raise exception 'app_version is required' using errcode = '22023'; end if;
    -- Binding and coverage for one install take turns (kova_private.lock_install), so coverage never reads an
    -- install as unbound while a binding is about to commit.
    perform kova_private.lock_install(report_client.install_id);
    select c.install_id, c.user_id into known, bound from public.app_clients c where c.install_id = report_client.install_id;
    if bound is not null and uid is not null and bound <> uid then return; end if;
    if not kova_private.admit_analytics('client', known, 500000) then return; end if;
    if report_client.config_keys is not null then
        select array_agg(distinct left(k, 64)) into keys from (select unnest(report_client.config_keys[1:64]) k) x where k ~ '^[a-z0-9_.]+$';
        keys := coalesce(keys, '{}');
    end if;
    insert into public.app_clients (install_id, platform, app_version, build, os_version, user_id, channel, config_keys)
    values (report_client.install_id, report_client.platform, left(report_client.app_version, 32), left(report_client.build, 32),
            left(report_client.os_version, 64), uid, ch, keys)
    on conflict (install_id) do update set platform = excluded.platform, app_version = excluded.app_version,
        build = excluded.build, os_version = excluded.os_version, channel = excluded.channel,
        config_keys = case when report_client.config_keys is not null then excluded.config_keys
                           when public.app_clients.platform = excluded.platform and public.app_clients.app_version is not distinct from excluded.app_version
                                and public.app_clients.build is not distinct from excluded.build then public.app_clients.config_keys
                           else null end,
        user_id = coalesce(public.app_clients.user_id, excluded.user_id), last_seen = now()
      where public.app_clients.user_id is null or uid is null or public.app_clients.user_id = uid;
    if not found then return; end if;
    if public.client_counted(report_client.platform, left(report_client.app_version, 32), left(report_client.build, 32), ch) then
        insert into public.app_client_days (day, platform, install_id, user_id)
        values ((now() at time zone 'utc')::date, report_client.platform, report_client.install_id, uid)
        on conflict (day, platform, install_id) do update
            set user_id = coalesce(public.app_client_days.user_id, excluded.user_id);
    end if;
end $$;

-- Coverage: finite in-range cells only, at most 100 per call and 1,000 miles per call, at most 2,000 cells per
-- install per day; rate limited (silently).
create or replace function public.report_coverage(install_id uuid, platform text, app_version text, cells jsonb)
returns void language plpgsql security definer set search_path = ''
as $$
#variable_conflict use_column
declare c jsonb; m real; lat numeric; lon numeric; budget real := 1000; today date := (now() at time zone 'utc')::date; held integer; reg text; known uuid; bound uuid;
begin
    if report_coverage.install_id is null then raise exception 'install_id is required' using errcode = '22023'; end if;
    if report_coverage.platform is null or report_coverage.platform not in ('ios', 'android', 'web') then raise exception 'Unknown platform' using errcode = '22023'; end if;
    if cells is null or jsonb_typeof(cells) <> 'array' or jsonb_array_length(cells) > 100 then raise exception 'cells must be an array of at most 100' using errcode = '22023'; end if;
    perform kova_private.lock_install(report_coverage.install_id);
    select x.install_id, x.user_id into known, bound from public.app_clients x where x.install_id = report_coverage.install_id;
    -- An install bound to an account takes coverage only from that account, so nobody else (signed out or
    -- signed in as someone else) can use up its daily cell allowance or pad its miles.
    if bound is not null and bound is distinct from auth.uid() then return; end if;
    if not kova_private.admit_analytics('coverage', known, 200000, jsonb_array_length(cells)) then return; end if;
    select count(*) into held from public.coverage_cells t
     where t.day = today and t.platform = report_coverage.platform and t.install_id = report_coverage.install_id;
    for c in select * from jsonb_array_elements(cells) loop
        continue when jsonb_typeof(c) <> 'object' or jsonb_typeof(c->'lat') <> 'number' or jsonb_typeof(c->'lon') <> 'number'
                   or jsonb_typeof(c->'miles') <> 'number';
        lat := round((c->>'lat')::numeric, 1); lon := round((c->>'lon')::numeric, 1);
        continue when lat not between -90 and 90 or lon not between -180 and 180;
        m := least(greatest((c->>'miles')::real, 0), 500, budget);
        continue when m <= 0;
        if not exists (select 1 from public.coverage_cells t where t.day = today and t.platform = report_coverage.platform
                         and t.install_id = report_coverage.install_id and t.cell_lat = lat and t.cell_lon = lon) then
            continue when held >= 2000;
            held := held + 1;
        end if;
        budget := budget - m;
        reg := case when c->>'region' ~ '^[A-Za-z0-9_-]{1,32}$' then c->>'region' end;
        insert into public.coverage_cells as t (day, platform, install_id, cell_lat, cell_lon, region, app_version,
                                                miles, miles_limit_db, miles_limit_osm, miles_limit_none, miles_rural, miles_sparse)
        values (today, report_coverage.platform, report_coverage.install_id, lat, lon, reg, left(report_coverage.app_version, 32), m,
                least(greatest(case when jsonb_typeof(c->'limit_db') = 'number' then (c->>'limit_db')::real else 0 end, 0), m),
                least(greatest(case when jsonb_typeof(c->'limit_osm') = 'number' then (c->>'limit_osm')::real else 0 end, 0), m),
                least(greatest(case when jsonb_typeof(c->'limit_none') = 'number' then (c->>'limit_none')::real else 0 end, 0), m),
                least(greatest(case when jsonb_typeof(c->'rural') = 'number' then (c->>'rural')::real else 0 end, 0), m),
                least(greatest(case when jsonb_typeof(c->'sparse') = 'number' then (c->>'sparse')::real else 0 end, 0), m))
        on conflict (day, platform, install_id, cell_lat, cell_lon) do update set
            miles = least(t.miles + excluded.miles, 2000),
            miles_limit_db = least(t.miles_limit_db + excluded.miles_limit_db, 2000),
            miles_limit_osm = least(t.miles_limit_osm + excluded.miles_limit_osm, 2000),
            miles_limit_none = least(t.miles_limit_none + excluded.miles_limit_none, 2000),
            miles_rural = least(t.miles_rural + excluded.miles_rural, 2000),
            miles_sparse = least(t.miles_sparse + excluded.miles_sparse, 2000),
            region = coalesce(excluded.region, t.region), app_version = excluded.app_version, updated_at = now();
        exit when budget <= 0;
    end loop;
end $$;

-- Box queries: finite corners, south <= north, west <= east, at most 0.6° a side.
create or replace function kova_private.check_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision)
returns void language plpgsql immutable set search_path = ''
as $$ begin
    if p_south is null or p_west is null or p_north is null or p_east is null
       or p_south in ('NaN'::float8, 'Infinity'::float8, '-Infinity'::float8) or p_north in ('NaN'::float8, 'Infinity'::float8, '-Infinity'::float8)
       or p_west in ('NaN'::float8, 'Infinity'::float8, '-Infinity'::float8) or p_east in ('NaN'::float8, 'Infinity'::float8, '-Infinity'::float8)
       or p_south < -90 or p_north > 90 or p_west < -180 or p_east > 180 or p_south > p_north or p_west > p_east then
        raise exception 'Box corners must be finite, in range and ordered' using errcode = '22023';
    end if;
    if p_north - p_south > 0.6 or p_east - p_west > 0.6 then
        raise exception 'Box is larger than 0.6 degrees a side' using errcode = '22023';
    end if;
end $$;

create or replace function public.speed_limits_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision, p_max integer default 6000)
returns jsonb language plpgsql stable security definer set search_path = '' as $f$
begin
    perform kova_private.check_box(p_south, p_west, p_north, p_east);
    return (select coalesce(jsonb_agg(jsonb_build_object('mph', t.mph, 'path', t.path, 'authoritative', t.authoritative)), '[]'::jsonb)
    from (
        select s.mph, s.path, s.authoritative
        from public.speed_limit_segments s
        where box(point(s.west, s.south), point(s.east, s.north)) && box(point(p_west, p_south), point(p_east, p_north))
          and s.region <> all (public.disabled_regions('speed_limits'))
          and s.source <> all (public.disabled_regions('speed_limit_sources'))
        order by s.authoritative desc, s.id
        limit least(greatest(coalesce(p_max, 6000), 1), 8000)
    ) t);
end $f$;

do $$ begin
    if to_regclass('public.enforcement_cameras') is not null then
        execute $fn$
        create or replace function public.cameras_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision)
        returns json language plpgsql stable security definer set search_path = ''
        as $body$ begin
            perform kova_private.check_box(p_south, p_west, p_north, p_east);
            return (select coalesce(json_agg(json_build_object('id', c.id, 'kind', c.kind, 'lat', c.lat, 'lon', c.lon,
                    'bearing', c.travel_bearing, 'mph', c.mph, 'name', c.name)), '[]'::json)
               from (select * from public.enforcement_cameras e
                      where e.lat between p_south and p_north and e.lon between p_west and p_east
                        and e.source <> all (public.disabled_regions('camera_sources'))
                      limit 2000) c);
        end $body$
        $fn$;
    end if;
end $$;

create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if auth.uid() is null then raise exception 'not signed in' using errcode = '42501'; end if;
    -- Only from a session that still exists: a token whose session was signed out (by the user elsewhere, or
    -- by an owner responding to a stolen session) cannot delete the account in the minutes before it expires.
    if not kova_private.session_live() then
        raise exception 'This sign-in has ended: sign in again to delete your account' using errcode = '42501';
    end if;
    -- An admin deleting their own account is an admin action: with two-factor required it needs an aal2
    -- session (and the last owner cannot go at all, see keep_an_owner).
    if exists (select 1 from public.admin_users a where a.user_id = auth.uid()) and not kova_private.mfa_ok() then
        raise exception 'Enter your two-factor code in Tower before deleting an admin account' using errcode = '42501';
    end if;
    -- Lock the account before reading its identities or sweeping its feedback (see admin_delete_user): linking
    -- Apple to it waits on this lock, so the check below sees every identity the deletion will remove.
    perform 1 from auth.users where id = auth.uid() for update;
    -- As in the iOS schema: where the delete-account function is installed, a Sign in with Apple account goes
    -- through it (it revokes Kova's Apple grant in the same transaction), never through this RPC.
    if to_regprocedure('public.delete_account_queuing_revocation(uuid,uuid,text,text,text)') is not null
       and exists (select 1 from auth.identities where user_id = auth.uid() and provider = 'apple') then
        raise exception 'Sign in with Apple accounts are deleted through the delete-account function' using errcode = '42501';
    end if;
    perform kova_private.forget_account_feedback(auth.uid());
    delete from auth.users where id = auth.uid();
end $$;

-- Sync snapshots: size caps, and the shared newest-wins contract (iOS supabase/schema.sql, kova-web
-- supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql), whatever order the schemas land in:
-- - `version` is issued by the database: 1 on insert, +1 on every update that changes the row (an identical
--   rewrite keeps it); whatever a client sends is ignored.
-- - 40001: an older write than the stored row, or a different one at the same time (a stale write).
-- - 23514: a time more than 5 minutes ahead of the database clock; DETAIL `server_time=<ISO>`.
-- Over an older schema (no version column) this adds the column and the trigger; over the iOS schema it
-- re-creates the same definition; an earlier 0027 revision's `sync_snapshots_touch` clamp (which rewrote the
-- validated timestamp after newest-wins had checked it) is dropped and never coexists with it. Applying the
-- iOS schema after 0027 re-creates the same trigger and drops the same clamp.
do $$ begin
    if not exists (select 1 from pg_constraint where conrelid = 'public.sync_snapshots'::regclass and conname = 'sync_snapshots_size_cap') then
        alter table public.sync_snapshots add constraint sync_snapshots_size_cap
            check (pg_column_size(favorites) <= 1048576 and pg_column_size(recents) <= 524288) not valid;
    end if;
end $$;
-- An unapplied web/iOS draft used a `revision` column; the iOS schema removes it, and so does this.
drop trigger if exists sync_snapshots_bump_revision on public.sync_snapshots;
drop function if exists public.sync_snapshots_bump_revision();
alter table public.sync_snapshots drop column if exists revision;
alter table public.sync_snapshots add column if not exists version bigint not null default 1;
-- Verbatim from the iOS supabase/schema.sql.
create or replace function public.sync_snapshots_newest_wins()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
    if new.updated_at is null then
        raise exception 'sync_snapshots.updated_at is required' using errcode = '23502';
    end if;
    if new.updated_at > now() + interval '5 minutes' then
        raise exception 'sync_snapshots.updated_at is in the future (check the device clock)'
            using errcode = '23514', detail = 'server_time=' || to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
    end if;
    if tg_op = 'INSERT' then
        new.version := 1;
        return new;
    end if;
    if old.updated_at is not null and new.updated_at < old.updated_at then
        raise exception 'stale snapshot: the stored copy is newer' using errcode = '40001';
    end if;
    if old.updated_at is not null and new.updated_at = old.updated_at then
        if new.favorites is distinct from old.favorites or new.recents is distinct from old.recents then
            raise exception 'stale snapshot: a different copy has the same time' using errcode = '40001';
        end if;
        new.version := old.version; -- the same write again: nothing changes
        return new;
    end if;
    new.version := old.version + 1;
    return new;
end;
$$;
-- The clamp is gone for good (trigger and function); the web's earlier version-only trigger is superseded.
drop trigger if exists sync_snapshots_touch on public.sync_snapshots;
drop function if exists public.sync_snapshots_touch();
drop trigger if exists sync_snapshots_version on public.sync_snapshots;
drop trigger if exists sync_snapshots_newest_wins on public.sync_snapshots;
-- Rows already stamped in the future (by the old clamp's absence or a fast clock) are brought back to now, as
-- the iOS schema does, with the trigger off (it would refuse moving a row's time back). One transaction.
update public.sync_snapshots set updated_at = now(), version = version + 1 where updated_at > now() + interval '5 minutes';
create trigger sync_snapshots_newest_wins
    before insert or update on public.sync_snapshots
    for each row execute function public.sync_snapshots_newest_wins();
revoke all on public.sync_snapshots from anon;

-- Every routine the API roles may execute, by exact signature, and who gets it. Section 9 grants these and
-- nothing else. Each admin_* entry was reviewed: its body refuses callers without the named role before doing
-- anything (or, for admin_mfa_status / admin_role / admin_can_write / admin_is_owner, answers only about the
-- caller). A routine missing from a database (one that came from a feature branch) is skipped. Anything else
-- an API role could call is reported by section 9 for manual review and stays ungranted.
create or replace function kova_private.api_grants()
returns table (sig text, grantees text)
language sql immutable set search_path = ''
as $$ values
    -- Apps, signed in or not. is_admin is the traffic_reports view's helper and answers only about the caller.
    ('public.report_client(uuid,text,text,text,text,text,text[])', 'anon, authenticated'),
    ('public.report_coverage(uuid,text,text,jsonb)', 'anon, authenticated'),
    -- 0028's hourly check-in (skipped until 0028 creates it; 0028 grants it then).
    ('public.report_client_hour(uuid,text,text,text,text,text,text[],integer)', 'anon, authenticated'),
    ('public.speed_limits_in_box(double precision,double precision,double precision,double precision,integer)', 'anon, authenticated'),
    ('public.cameras_in_box(double precision,double precision,double precision,double precision)', 'anon, authenticated'),
    ('public.disabled_regions(text)', 'anon, authenticated'),
    ('public.is_admin()', 'anon, authenticated'),
    -- Storage policies run as the caller: upload for both, read and delete for authenticated.
    ('kova_policy.feedback_screenshot_slot_open(text)', 'anon, authenticated'),
    ('kova_policy.feedback_screenshot_referenced(text)', 'authenticated'),
    ('kova_policy.feedback_screenshot_deletable(text)', 'authenticated'),
    -- The feedback insert policy (section 4) runs as the caller, signed in or not.
    ('kova_policy.feedback_screenshot_owned_by_caller(text,uuid)', 'anon, authenticated'),
    ('kova_policy.feedback_screenshot_anonymous_proof(text,uuid)', 'anon, authenticated'),
    -- Apps, signed in.
    ('public.delete_my_account()', 'authenticated'),
    -- Tower.
    ('public.admin_mfa_status()', 'authenticated'),
    ('public.admin_role()', 'authenticated'),
    ('public.admin_can_write()', 'authenticated'),
    ('public.admin_is_owner()', 'authenticated'),
    ('public.admin_activity(timestamp with time zone,integer,text[])', 'authenticated'),
    ('public.admin_approve_mfa_factor(uuid)', 'authenticated'),
    ('public.admin_block_reporter(uuid,text)', 'authenticated'),
    ('public.admin_cameras()', 'authenticated'),
    ('public.admin_clear_error_group(text,text,bigint[])', 'authenticated'),
    ('public.admin_client_errors(integer,text,text)', 'authenticated'),
    ('public.admin_config_readers()', 'authenticated'),
    ('public.admin_coverage(integer)', 'authenticated'),
    ('public.admin_delete_feedback(uuid[])', 'authenticated'),
    ('public.admin_delete_user(uuid)', 'authenticated'),
    ('public.admin_digest(timestamp with time zone,boolean)', 'authenticated'),
    ('public.admin_digest_runs()', 'authenticated'),
    ('public.admin_feedback_contacts(uuid[])', 'authenticated'),
    ('public.admin_grant(uuid,text)', 'authenticated'),
    ('public.admin_list()', 'authenticated'),
    ('public.admin_live_builds()', 'authenticated'),
    ('public.admin_map_data()', 'authenticated'),
    ('public.admin_messages()', 'authenticated'),
    ('public.admin_mfa_factors()', 'authenticated'),
    ('public.admin_moderation(integer,integer)', 'authenticated'),
    ('public.admin_platform_users()', 'authenticated'),
    -- 0028's usage heatmap (skipped until 0028 creates it; 0028 grants it then).
    ('public.admin_usage_heatmap(integer,text)', 'authenticated'),
    ('public.admin_purge_reports(integer)', 'authenticated'),
    ('public.admin_reject_mfa_factor(uuid)', 'authenticated'),
    ('public.admin_request_ip_source()', 'authenticated'),
    ('public.admin_resolve_flagged_report(uuid,text)', 'authenticated'),
    ('public.admin_revoke(uuid)', 'authenticated'),
    ('public.admin_search(text)', 'authenticated'),
    ('public.admin_set_banned(uuid,timestamp with time zone)', 'authenticated'),
    ('public.admin_set_digest(boolean)', 'authenticated'),
    ('public.admin_set_ip_header(text)', 'authenticated'),
    ('public.admin_set_require_mfa(boolean,uuid[])', 'authenticated'),
    ('public.admin_set_role(uuid,text)', 'authenticated'),
    ('public.admin_sign_out_user(uuid)', 'authenticated'),
    ('public.admin_speed_authority()', 'authenticated'),
    ('public.admin_speed_limit_counties(boolean)', 'authenticated'),
    ('public.admin_stats()', 'authenticated'),
    ('public.admin_system()', 'authenticated'),
    ('public.admin_tile_data()', 'authenticated'),
    ('public.admin_unblock_reporter(uuid)', 'authenticated'),
    ('public.admin_user_by_email(text)', 'authenticated'),
    ('public.admin_user_detail(uuid)', 'authenticated'),
    ('public.admin_user_labels(uuid[])', 'authenticated'),
    ('public.admin_user_overview()', 'authenticated'),
    ('public.admin_user_reports(uuid,integer)', 'authenticated'),
    ('public.admin_users_page(text,text,boolean,integer,integer)', 'authenticated'),
    ('public.admin_versions()', 'authenticated'),
    ('public.admin_whoami()', 'authenticated'),
    -- Answers only about the caller (is_admin() on an aal2 session); tower-tiles asks it with the caller's token.
    ('public.admin_tiles_ok()', 'authenticated')
$$;
revoke all on function kova_private.api_grants() from public, anon, authenticated;

-- Routines in the API schemas that are not on the reviewed list, for the owner to review (the migration
-- reports them and grants them to nobody but the service role). Triggers and extension members excluded.
create or replace function kova_private.unreviewed_routines()
returns table (routine text)
language sql stable set search_path = ''
as $$ select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname in ('public', 'kova_policy') and p.prokind in ('f', 'p')
         and p.prorettype <> 'trigger'::regtype
         and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
         and not exists (select 1 from kova_private.api_grants() g where to_regprocedure(g.sig) = p.oid)
         -- Reviewed by exact signature: internal or service-role only, never granted to the API roles. A new
         -- overload of one of these names is not reviewed and is reported.
         and p.oid not in (select to_regprocedure(r.sig) from unnest(array[
              'public.admin_log(text, text, text, jsonb)', 'public.is_blocked_reporter()',
              'public.client_counted(text, text, text, text)', 'public.storage_orphan_screenshots(integer)',
              'public.push_test_allowed(uuid)', 'public.push_recipient_now(uuid, text)',
              'public.digest_recipient_now(uuid)', 'public.tiles_check_allowed(uuid)',
              -- The iOS delete-account function's routines (kova-maps supabase/schema.sql): granted to the
              -- service role only (the delete-account Edge Function), never to the API roles.
              'public.authorize_account_deletion(uuid, uuid, text)',
              'public.delete_account_queuing_revocation(uuid, uuid, text, text, text)',
              -- iOS standalone orphan-screenshot sweep (kova-maps supabase/schema.sql): service role only;
              -- queues nothing while Tower's tombstones exist.
              'public.queue_orphan_screenshots(integer)']) r(sig) where to_regprocedure(r.sig) is not null)
       order by 1 $$;
revoke all on function kova_private.unreviewed_routines() from public, anon, authenticated;

-- tower-push's test path (a signed-in admin sending to their own devices): at most 5 an hour per admin.
-- Called by the Edge Function with the service role, so the API roles never get it.
create or replace function public.push_test_allowed(who uuid)
returns boolean language sql volatile security definer set search_path = ''
as $$ select who is not null and kova_private.take('push-test:u:' || who::text, 5, interval '1 hour') $$;

-- tower-tiles (Map data's tile status, fetched server-side from tiles.kovamaps.com): at most 60 checks in any
-- rolling hour per admin, so a stolen admin token cannot turn the function into a request pump. A rolling
-- window (each check's own time, not a clock-hour bucket), so no burst of 120 fits around an hour boundary.
-- Checks from one admin are serialised by a transaction lock. Service role only.
create table if not exists kova_private.tile_checks (
    user_id uuid not null,
    at timestamptz not null default now()
);
create index if not exists tile_checks_user_at on kova_private.tile_checks (user_id, at);
revoke all on kova_private.tile_checks from public, anon, authenticated;
create or replace function public.tiles_check_allowed(who uuid)
returns boolean language plpgsql volatile security definer set search_path = ''
as $$
begin
    if who is null then return false; end if;
    perform pg_advisory_xact_lock(hashtextextended('tiles-check:' || who::text, 0));
    -- Expired checks of every admin go (the table only ever holds the last hour; no account data lingers).
    delete from kova_private.tile_checks where at <= now() - interval '1 hour';
    if (select count(*) from kova_private.tile_checks where user_id = who) >= 60 then return false; end if;
    insert into kova_private.tile_checks (user_id) values (who);
    return true;
end $$;

-- tower-tiles is for Tower admins on a two-factor (aal2) session, whether or not the owner switch requires
-- two-factor for the rest of Tower (is_admin() alone accepts a first-factor session while it is off). Same test
-- as mfa_ok() when two-factor is required: an aal2 token, every verified factor on the account approved, and the
-- live session aal2 through an approved factor (session_factor_approved). A factor the account verified but no
-- owner approved does not open it. Answers only about the caller; tower-tiles calls it with the caller's token.
drop function if exists kova_private.session_aal2();
create or replace function public.admin_tiles_ok()
returns boolean language sql stable security definer set search_path = ''
as $$ select public.is_admin()
          and coalesce(kova_private.jwt_claim('aal'), 'aal1') = 'aal2'
          and kova_private.mfa_factors_approved(auth.uid())
          and kova_private.session_factor_approved() $$;
revoke all on function public.admin_tiles_ok() from public, anon, authenticated;
grant execute on function public.admin_tiles_ok() to authenticated, service_role;

-- ===========================================================================================
-- 9. Execute privileges and table grants
-- ===========================================================================================
-- Start from nothing for the API roles on every function in public and kova_private (extension functions
-- excluded), keep the service role, then grant back only what clients call.
do $$ declare f record; begin
    for f in select p.oid::regprocedure as sig
               from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname in ('public', 'kova_private', 'kova_policy') and p.prokind in ('f', 'p')
                and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e') loop
        execute format('revoke all on routine %s from public, anon, authenticated', f.sig);
        execute format('grant execute on routine %s to service_role', f.sig);
    end loop;
end $$;

do $$ declare g record; r text; begin
    for g in select * from kova_private.api_grants() loop
        if to_regprocedure(g.sig) is null then
            raise notice 'Not in this database, not granted: %', g.sig;
            continue;
        end if;
        execute format('grant execute on function %s to %s', to_regprocedure(g.sig), g.grantees);
    end loop;
    for r in select * from kova_private.unreviewed_routines() loop
        raise warning 'Not granted to the API roles, review it by hand: %', r;
    end loop;
end $$;

-- New functions get no execute for PUBLIC/anon/authenticated unless a migration grants it.
alter default privileges revoke execute on functions from public;
alter default privileges in schema public revoke execute on functions from anon, authenticated;
alter default privileges in schema kova_private revoke all on tables from anon, authenticated;
alter default privileges in schema kova_policy revoke execute on functions from anon, authenticated;
do $$ begin
    if exists (select 1 from pg_roles where rolname = 'supabase_admin') then
        begin
            execute 'alter default privileges for role supabase_admin revoke execute on functions from public';
            execute 'alter default privileges for role supabase_admin in schema public revoke execute on functions from anon, authenticated';
        exception when insufficient_privilege then
            raise notice 'Could not change supabase_admin default privileges (needs that role); postgres defaults were changed.';
        end;
    end if;
end $$;

-- Signed-out apps read only (key, value) of app_config. Tower (authenticated) keeps the full rows.
revoke select on public.app_config from anon;
grant select (key, value) on public.app_config to anon;

-- Private tables the API roles never need directly.
do $$ declare t text; begin
    foreach t in array array['admin_users', 'admin_audit_log', 'admin_notes', 'admin_tags', 'push_subscriptions', 'app_clients',
                             'app_client_days', 'coverage_cells', 'test_builds', 'data_regions', 'app_message_reads'] loop
        if to_regclass('public.' || t) is not null then execute format('revoke all on public.%I from anon', t); end if;
    end loop;
    if to_regclass('public.admin_users') is not null then execute 'revoke all on public.admin_users from authenticated'; end if;
end $$;
-- Writes the API roles hold on public tables without any policy that could allow them (RLS already refuses
-- them; the grant goes so a later policy cannot open them by accident), and TRUNCATE/REFERENCES/TRIGGER,
-- which no client uses and RLS does not cover.
do $$ declare t record; c text; r text; begin
    for t in select c2.oid, c2.relname from pg_class c2 join pg_namespace n on n.oid = c2.relnamespace
              where n.nspname = 'public' and c2.relkind in ('r', 'p') loop
        execute format('revoke truncate, references, trigger on public.%I from public, anon, authenticated', t.relname);
        foreach r in array array['anon', 'authenticated'] loop
            foreach c in array array['INSERT', 'UPDATE', 'DELETE'] loop
                if not exists (select 1 from pg_policies p where p.schemaname = 'public' and p.tablename = t.relname
                                and p.cmd in (c, 'ALL') and (r = any(p.roles) or 'public' = any(p.roles))) then
                    execute format('revoke %s on public.%I from %I', c, t.relname, r);
                end if;
            end loop;
        end loop;
    end loop;
end $$;
-- Tower triages feedback (status, note); nothing else on a row is editable through the API.
revoke update on public.feedback from public, anon, authenticated;
grant update (status, admin_note) on public.feedback to authenticated;
-- Feedback is deleted only through admin_delete_feedback, which tombstones its screenshot. A REST delete would
-- free the screenshot's name for a new upload while Tower still had the old object to remove.
drop policy if exists "Admins delete" on public.feedback;
revoke delete on public.feedback from public, anon, authenticated;
-- Anonymous feedback stays insert-only, on the app's columns.
revoke all on public.feedback from anon;
grant insert (id, created_at, user_id, kind, message, contact, diagnostics, screenshot_path) on public.feedback to anon, authenticated;

-- ===========================================================================================
-- 10. Digest cron: secret from Vault at run time
-- ===========================================================================================
-- After applying: select vault.create_secret('<DIGEST_SECRET>', 'digest_secret');  (and rotate the secret:
-- the old one sat in cron.job and cron.job_run_details). A secret the feature branch's schedule kept in
-- kova_private.settings ('digest_secret') is moved into Vault here when Vault has none, then deleted.
--
-- Run history for Tower's Admins page (Daily digest -> Recent sends): run_digest() records every run in
-- kova_private.digest_runs, including one it could not send. pg_net answers asynchronously and keeps
-- responses for about six hours, so a settle job every 10 minutes copies each outcome into the row.
-- (Folded in from supabase/digest-cron.sql on the Tower feature branch; same table, parser and outcomes.)
create table if not exists kova_private.digest_runs (request_id bigint primary key, at timestamptz not null default now());
alter table kova_private.digest_runs add column if not exists id bigint generated always as identity;
alter table kova_private.digest_runs add column if not exists status_code integer;
alter table kova_private.digest_runs add column if not exists detail text;
alter table kova_private.digest_runs add column if not exists settled_at timestamptz;
alter table kova_private.digest_runs add column if not exists timed_out boolean;
-- sent | skipped | failed | timed_out | not_sent | unknown
alter table kova_private.digest_runs add column if not exists outcome text;
alter table kova_private.digest_runs drop constraint if exists digest_runs_pkey;
alter table kova_private.digest_runs alter column request_id drop not null;
do $$ begin
    if not exists (select 1 from pg_constraint where conname = 'digest_runs_id_pkey') then
        alter table kova_private.digest_runs add constraint digest_runs_id_pkey primary key (id);
    end if;
end $$;
alter table kova_private.digest_runs enable row level security;
revoke all on kova_private.digest_runs from public, anon, authenticated;

-- One parser for a digest response: 'sent' needs a positive number "sent"; 'skipped' a text "skipped"
-- reason; any other 2xx is 'unknown'; non-2xx, or a pg_net error with no HTTP status, is 'failed'; a
-- timeout is 'timed_out'. Never raises.
drop function if exists kova_private.digest_outcome(integer, boolean, text);
create or replace function kova_private.digest_result(status integer, timed_out boolean, content text, error_msg text)
returns table (outcome text, detail text) language plpgsql immutable set search_path = ''
as $$
declare j jsonb;
begin
    if coalesce(timed_out, false) then outcome := 'timed_out'; detail := 'timed out after 10 s'; return next; return; end if;
    if status is null then outcome := 'failed'; detail := coalesce(left(error_msg, 300), 'no HTTP status'); return next; return; end if;
    if status not between 200 and 299 then outcome := 'failed'; detail := left('HTTP ' || status || ': ' || coalesce(error_msg, content, ''), 300); return next; return; end if;
    begin j := content::jsonb; exception when others then j := null; end;
    if j is not null and jsonb_typeof(j) = 'object' then
        if jsonb_typeof(j->'skipped') = 'string' then outcome := 'skipped'; detail := left('skipped: ' || (j->>'skipped'), 300); return next; return; end if;
        if jsonb_typeof(j->'sent') = 'number' and (j->>'sent')::numeric > 0 then outcome := 'sent'; detail := left('sent to ' || (j->>'sent'), 60); return next; return; end if;
    end if;
    outcome := 'unknown'; detail := left(coalesce(content, ''), 300); return next;
end $$;
revoke all on function kova_private.digest_result(integer, boolean, text, text) from public, anon, authenticated;

-- Copies each response before pg_net expires it. Needs pg_net's net._http_response; does nothing without it.
create or replace function kova_private.settle_digest_runs()
returns void language plpgsql security definer set search_path = ''
as $$ begin
    if to_regclass('net._http_response') is not null then
        execute $q$
            update kova_private.digest_runs r
               set status_code = h.status_code, timed_out = coalesce(h.timed_out, false), settled_at = now(),
                   outcome = d.outcome, detail = d.detail
              from net._http_response h, kova_private.digest_result(h.status_code, h.timed_out, h.content::text, h.error_msg) d
             where h.id = r.request_id and r.settled_at is null $q$;
    end if;
    -- A response that expired before being settled (should not happen with a 10-minute settle).
    update kova_private.digest_runs set settled_at = now(), outcome = 'failed', detail = coalesce(detail, 'no response recorded')
     where settled_at is null and request_id is not null and at < now() - interval '5 hours';
    delete from kova_private.digest_runs where at < now() - interval '60 days';
end $$;
revoke all on function kova_private.settle_digest_runs() from public, anon, authenticated;

-- The feature branch's one-time repair of rows settled before the parser existed (recorded in settings).
do $$ begin
    if not exists (select 1 from kova_private.settings where key = 'digest_backfill_v1') then
        update kova_private.digest_runs set outcome = case
                when request_id is null then 'not_sent'
                when timed_out is true or detail in ('timed out', 'timed out after 20 s', 'timed out after 10 s') then 'timed_out'
                when status_code between 200 and 299 and detail ~ '^sent to [1-9][0-9]*$' then 'sent'
                when status_code between 200 and 299 and detail like 'skipped: %' then 'skipped'
                when status_code is not null and status_code not between 200 and 299 then 'failed'
                when status_code is null then 'failed'
                else 'unknown' end
         where settled_at is not null and (outcome is null or outcome = 'unknown') and settled_at < now();
        insert into kova_private.settings (key, value) values ('digest_backfill_v1', now()::text);
    end if;
end $$;

-- This environment's tower-digest function, from kova_private.settings 'digest_url' (https only), or null.
-- There is deliberately no default: production and staging each set their own before 0027.
create or replace function kova_private.digest_url()
returns text language sql stable security definer set search_path = ''
as $$ select nullif(trim(value), '') from kova_private.settings where key = 'digest_url' and trim(value) ~ '^https://[^/\s]+/\S*$' $$;
revoke all on function kova_private.digest_url() from public, anon, authenticated;

create or replace function kova_private.run_digest()
returns void language plpgsql security definer set search_path = ''
as $$
declare s text; u text := kova_private.digest_url(); rid bigint;
begin
    -- No default URL: a staging project must never post its secret to production's function.
    if u is null then
        insert into kova_private.digest_runs (outcome, detail, settled_at)
        values ('not_sent', 'no digest URL: set kova_private.settings digest_url to this project''s tower-digest function', now());
        raise warning 'digest_url is not set in kova_private.settings; digest not sent';
        return;
    end if;
    s := kova_private.vault_secret('digest_secret');
    if s is null then
        insert into kova_private.digest_runs (outcome, detail, settled_at) values ('not_sent', 'digest_secret is not in Vault', now());
        raise notice 'digest_secret is not in Vault; digest skipped';
        return;
    end if;
    select net.http_post(url := u, body := '{}'::jsonb,
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-digest-secret', s), timeout_milliseconds := 10000) into rid;
    insert into kova_private.digest_runs (request_id) values (rid);
end $$;
revoke all on function kova_private.run_digest() from public, anon, authenticated;

-- Last ten runs and their outcomes, for any admin (outcomes and HTTP status only: no addresses or content
-- beyond the function's own short reply). Unsettled runs are read live from pg_net when it has them.
create or replace function public.admin_digest_runs()
returns json language plpgsql stable security definer set search_path = ''
as $$
declare res json;
begin
    if not public.is_admin() then raise exception 'Not an admin' using errcode = '42501'; end if;
    if to_regclass('net._http_response') is null then
        return (select coalesce(json_agg(x order by x.at desc), '[]'::json) from (
            select r.at, r.status_code, case when r.settled_at is not null then coalesce(r.outcome, 'unknown') else 'sending' end as outcome,
                   case when r.settled_at is not null then r.detail end as detail
              from kova_private.digest_runs r order by r.at desc limit 10) x);
    end if;
    execute $q$
        select coalesce(json_agg(x order by x.at desc), '[]'::json) from (
            select r.at, coalesce(r.status_code, h.status_code) as status_code,
                   case when r.settled_at is not null then coalesce(r.outcome, 'unknown')
                        when h.id is null then 'sending'
                        else coalesce(d.outcome, 'failed') end as outcome,
                   case when r.settled_at is not null then r.detail when h.id is null then null else d.detail end as detail
              from kova_private.digest_runs r left join net._http_response h on h.id = r.request_id
              left join lateral kova_private.digest_result(h.status_code, h.timed_out, h.content::text, h.error_msg) d on true
             order by r.at desc limit 10) x $q$ into res;
    return res;
end $$;
-- On api_grants()' list; granted here too because section 9 runs before this function exists on a database
-- that never had the feature branch's digest-cron.sql.
revoke all on function public.admin_digest_runs() from public, anon, authenticated;
grant execute on function public.admin_digest_runs() to authenticated, service_role;

-- The feature branch's schedule read the secret from kova_private.settings (kova_private.run_tower_digest()).
-- Move it into Vault when Vault has none, and only once the copy reads back from Vault delete the plaintext
-- row and the old function. vault.create_secret is found by name and called with named arguments, so both
-- Supabase's four-argument version (new_secret, new_name, new_description, new_key_id) and a two-argument
-- one work. If the copy cannot run, the plaintext row and run_tower_digest() stay, the 'tower-digest' job
-- keeps running the old function (schedule_digest below never points it at the Vault-only runner while
-- the plaintext row exists), a WARNING is raised and a not_sent run says so on Recent sends.
-- Vault already holding digest_secret: the plaintext copy is removed only when the two values match. When they
-- differ, nothing is removed or rescheduled (the old job keeps the working plaintext secret), a WARNING is
-- raised and Recent sends shows "secrets differ"; the owner resolves it (docs/security-migration.md).
-- Returns 'moved', 'vault' (Vault already had the same value; plaintext removed), 'none' (nothing to move),
-- 'conflict' (Vault and settings differ; both kept) or 'kept' (the copy could not run; plaintext kept).
create or replace function kova_private.digest_secret_to_vault()
returns text language plpgsql security definer set search_path = ''
as $$
declare legacy text; why text;
begin
    select value into legacy from kova_private.settings where key = 'digest_secret';
    if coalesce(trim(legacy), '') = '' then
        delete from kova_private.settings where key = 'digest_secret';
        drop function if exists kova_private.run_tower_digest();
        return 'none';
    end if;
    if kova_private.vault_secret('digest_secret') is not null then
        if kova_private.vault_secret('digest_secret') is distinct from legacy then
            raise warning 'digest_secret differs between Vault and kova_private.settings. Nothing was removed; the old digest job stays only if it posts to this environment''s digest_url (see schedule_digest). Update Vault to the working secret, or delete the stale Vault entry, then re-run 0027 (see docs/security-migration.md).';
            insert into kova_private.digest_runs (outcome, detail, settled_at)
            values ('not_sent', 'secrets differ: digest_secret in Vault is not the one in kova_private.settings. Only an old job posting to digest_url keeps running until they match; then re-run 0027.', now());
            return 'conflict';
        end if;
        delete from kova_private.settings where key = 'digest_secret';
        drop function if exists kova_private.run_tower_digest();
        return 'vault';
    end if;
    if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'vault' and p.proname = 'create_secret') then
        why := 'Vault (vault.create_secret) is not installed';
    else
        begin
            execute 'select vault.create_secret(new_secret => $1, new_name => $2)' using legacy, 'digest_secret';
            if kova_private.vault_secret('digest_secret') is distinct from legacy then why := 'the copy did not read back from vault.decrypted_secrets'; end if;
        exception when others then
            why := 'vault.create_secret failed: ' || sqlerrm;
        end;
    end if;
    if why is null then
        delete from kova_private.settings where key = 'digest_secret';
        drop function if exists kova_private.run_tower_digest();
        return 'moved';
    end if;
    raise warning 'digest_secret was NOT moved into Vault (%). It stays in kova_private.settings; the old digest job stays only if it posts to this environment''s digest_url. Store it in Vault and re-run 0027 (see docs/security-migration.md).', why;
    insert into kova_private.digest_runs (outcome, detail, settled_at)
    values ('not_sent', left('digest_secret is still in plaintext settings, not Vault: ' || why || '. Only an old job posting to digest_url keeps running until it is moved; then re-run 0027.', 300), now());
    return 'kept';
end $$;
revoke all on function kova_private.digest_secret_to_vault() from public, anon, authenticated;

-- Where an inherited 'tower-digest' command posts: an https URL written into the command (old schedules
-- carried the URL and the secret inline), else, for the feature branch's run_tower_digest(), the digest_url
-- setting when that function reads it (its fallback was production's URL, so without the setting the answer
-- is unknown), else a URL written into that function. Null when it cannot be told.
create or replace function kova_private.legacy_digest_url(command text)
returns text language plpgsql stable security definer set search_path = ''
as $$
declare src text;
begin
    if command ~ 'https://' then return substring(command from 'https://[^''"\s)]+'); end if;
    if command ~ 'run_tower_digest' and to_regprocedure('kova_private.run_tower_digest()') is not null then
        select p.prosrc into src from pg_proc p where p.oid = to_regprocedure('kova_private.run_tower_digest()');
        if src ~ 'digest_url' then return kova_private.digest_url(); end if;
        return substring(src from 'https://[^''"\s)]+');
    end if;
    return null;
end $$;
revoke all on function kova_private.legacy_digest_url(text) from public, anon, authenticated;

-- A cron command (or a recorded run of one) that carries the digest secret inline: an x-digest-secret header
-- in any case, or the value of the secret itself (from Vault or a plaintext setting, 8 characters or more).
-- Never returns or logs the secret.
create or replace function kova_private.carries_digest_secret(command text)
returns boolean language plpgsql stable security definer set search_path = ''
as $$
declare secret text;
begin
    if command is null then return false; end if;
    if command ilike '%x-digest-secret%' then return true; end if;
    foreach secret in array array[(select s.value from kova_private.settings s where s.key = 'digest_secret'),
                                  kova_private.vault_secret('digest_secret')] loop
        if length(secret) >= 8 and strpos(command, secret) > 0 then return true; end if;
    end loop;
    return false;
end $$;
revoke all on function kova_private.carries_digest_secret(text) from public, anon, authenticated;

-- Schedules the digest (Vault-only runner) and the settle job, and always inspects an existing 'tower-digest'
-- job first. A job that carries the secret in its own command (an old inline schedule with an x-digest-secret
-- header, or any command that is neither runner) is always unscheduled, with a WARNING: its secret sits in
-- cron.job and is copied into cron.job_run_details on every run. Otherwise it is unscheduled when digest_url
-- is not set (an inherited command may post to production), and, while a plaintext digest_secret remains,
-- when it is the Vault-only runner or when the URL it posts to is not this environment's digest_url. The
-- only legacy job ever kept is the feature branch's 'select kova_private.run_tower_digest()' (its secret is
-- read from settings at run time, never written into the command), while the plaintext secret remains and it
-- posts to digest_url; otherwise the Vault-only run_digest() is scheduled, or nothing. Each unscheduling or
-- refusal raises a WARNING and records a not_sent run with the reason.
-- Returns 'scheduled', 'kept old schedule', 'unscheduled', 'not scheduled', 'no digest url' or 'no pg_cron'.
create or replace function kova_private.schedule_digest()
returns text language plpgsql security definer set search_path = ''
as $$
declare
    plaintext boolean := exists (select 1 from kova_private.settings where key = 'digest_secret');
    u text := kova_private.digest_url();
    vault_runner constant text := 'select kova_private.run_digest()';
    job text;
    why text;
    stale record;
begin
    if to_regclass('cron.job') is null then
        raise notice 'pg_cron is not installed; schedule kova_private.run_digest() and kova_private.settle_digest_runs() once it is (see docs/security-migration.md).';
        return 'no pg_cron';
    end if;
    if exists (select 1 from cron.job where jobname = 'tower-digest-settle') then perform cron.unschedule('tower-digest-settle'); end if;
    perform cron.schedule('tower-digest-settle', '*/10 * * * *', 'select kova_private.settle_digest_runs()');
    -- Any job, whatever its name, whose command carries the digest secret inline (an x-digest-secret header in
    -- any case, or the secret's value itself) is unscheduled: cron.job keeps the command and job_run_details
    -- copies it on every run. 'tower-digest' is inspected below, with the reason recorded.
    for stale in select c.jobid, c.jobname from cron.job c
                  where c.jobname is distinct from 'tower-digest' and kova_private.carries_digest_secret(c.command) loop
        if stale.jobname is not null then perform cron.unschedule(stale.jobname);
        else execute 'select cron.unschedule($1)' using stale.jobid; end if;
        raise warning 'cron job % (id %) was unscheduled: its command carried the digest secret inline. Only the Vault-backed runner (kova_private.run_digest()) may send the digest (see docs/security-migration.md).',
            coalesce(quote_literal(stale.jobname), 'without a name'), stale.jobid;
        insert into kova_private.digest_runs (outcome, detail, settled_at)
        values ('not_sent', left('cron job ' || coalesce(stale.jobname, '#' || stale.jobid) || ' unscheduled: it carried the digest secret inline.', 300), now());
    end loop;
    begin
        if to_regclass('cron.job_run_details') is not null then
            delete from cron.job_run_details d where kova_private.carries_digest_secret(d.command);
        end if;
    exception when insufficient_privilege then
        raise notice 'Could not clear old digest runs from cron.job_run_details; delete them by hand (see docs/security-migration.md).';
    end;

    select c.command into job from cron.job c where c.jobname = 'tower-digest';
    -- Never keep a command that carries the secret itself: only the two runners (which read it at run time,
    -- from Vault or from settings) are ever left scheduled.
    if job is not null and trim(job) <> vault_runner
       and trim(job) !~* '^select\s+kova_private\.run_tower_digest\(\)\s*;?$' then
        perform cron.unschedule('tower-digest');
        why := case when job ~* 'x-digest-secret' then 'it carried the digest secret inline in its command'
                    else 'its command is not a known digest runner (it may carry the secret inline)' end;
        raise warning 'tower-digest was unscheduled: %. Only the Vault-backed runner (kova_private.run_digest()) is scheduled in its place (see docs/security-migration.md).', why;
        insert into kova_private.digest_runs (outcome, detail, settled_at)
        values ('not_sent', left('tower-digest unscheduled: ' || why || '. Only the Vault-backed runner is scheduled in its place.', 300), now());
        job := null;
        why := null;
    end if;
    if job is not null then
        if u is null then
            why := 'no digest URL is set for this environment (kova_private.settings digest_url)';
        elsif plaintext and trim(job) = vault_runner then
            why := 'the Vault-only runner cannot run while digest_secret is still in plaintext settings';
        elsif plaintext and kova_private.legacy_digest_url(job) is distinct from u then
            why := 'it posts to ' || coalesce(kova_private.legacy_digest_url(job), 'an unknown URL') || ', not this environment''s digest_url';
        end if;
        if why is not null then
            perform cron.unschedule('tower-digest');
            raise warning 'tower-digest was unscheduled: %. Fix it and re-run 0027 (see docs/security-migration.md).', why;
            insert into kova_private.digest_runs (outcome, detail, settled_at)
            values ('not_sent', left('tower-digest unscheduled: ' || why || '. Fix it, then re-run 0027.', 300), now());
            return case when u is null then 'no digest url' else 'unscheduled' end;
        end if;
    end if;

    if plaintext then
        if job is not null then
            raise warning 'tower-digest keeps its old runner: digest_secret is still in kova_private.settings (it posts to digest_url).';
            return 'kept old schedule';
        end if;
        raise warning 'tower-digest was not scheduled: digest_secret is still in kova_private.settings, and the Vault-only runner never runs beside it.';
        insert into kova_private.digest_runs (outcome, detail, settled_at)
        values ('not_sent', 'tower-digest not scheduled: digest_secret is still in plaintext settings. Move it into Vault, then re-run 0027.', now());
        return 'not scheduled';
    end if;
    if u is null then
        raise warning 'tower-digest was not scheduled: kova_private.settings digest_url is not set (an https URL of this project''s tower-digest function). Set it and re-run 0027 or supabase/digest-cron.sql.';
        insert into kova_private.digest_runs (outcome, detail, settled_at)
        values ('not_sent', 'no digest URL: the digest is not scheduled until kova_private.settings digest_url is set; then re-run 0027', now());
        return 'no digest url';
    end if;
    if job is not null then perform cron.unschedule('tower-digest'); end if;
    perform cron.schedule('tower-digest', '0 13 * * *', vault_runner);
    return 'scheduled';
end $$;
revoke all on function kova_private.schedule_digest() from public, anon, authenticated;

select kova_private.digest_secret_to_vault();
select kova_private.schedule_digest();

-- ===========================================================================================
-- 11. Every SECURITY DEFINER function runs with a fixed search_path
-- ===========================================================================================
-- Functions written above use search_path = ''. Older ones (and ones only live) that set none ran with the
-- caller's path; they get the path API callers already had, with pg_temp last so a temporary object can never
-- shadow a table or function. Extension-owned functions are left to their extension.
do $$ declare f record; path text; begin
    path := case when exists (select 1 from pg_namespace where nspname = 'extensions') then 'public, extensions, pg_temp' else 'public, pg_temp' end;
    for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname in ('public', 'kova_private') and p.prosecdef
                and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')
                and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e') loop
        execute format('alter function %s set search_path = %s', f.sig, path);
        raise notice 'Pinned search_path on %', f.sig;
    end loop;
end $$;
-- Nobody creates objects in public through the API roles (only migrations, as postgres, do).
revoke create on schema public from public, anon, authenticated;

notify pgrst, 'reload schema';
commit;
