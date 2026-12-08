-- Rows that exist before 0027 and that the migration must clean up or keep. Checked in 0027_security_test.sql.
insert into auth.users (id, email, created_at) values
    ('00000000-0000-0000-0000-0000000000d1', 'legacy-admin@kova.test', now() - interval '90 days'),
    ('00000000-0000-0000-0000-0000000000d2', 'former-admin@kova.test', now() - interval '90 days');
insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-0000000000d1', 'owner');
-- An audit row with a deleted account's full e-mail (0005's admin_delete_user wrote these).
insert into public.admin_audit_log (actor, action, target_type, target_id, details)
values ('00000000-0000-0000-0000-0000000000d1', 'user_deleted', 'user', '00000000-0000-0000-0000-0000000000e9', '{"email": "gone.user@example.org"}');
-- Push devices: one fine, one on an unknown host, one whose owner is no longer an admin.
insert into public.push_subscriptions (user_id, endpoint, p256dh, auth) values
    ('00000000-0000-0000-0000-0000000000d1', 'https://fcm.googleapis.com/fcm/send/legacy-ok', 'k', 'a'),
    ('00000000-0000-0000-0000-0000000000d1', 'https://push.example.net/legacy-bad-host', 'k', 'a'),
    ('00000000-0000-0000-0000-0000000000d2', 'https://fcm.googleapis.com/fcm/send/legacy-orphan', 'k', 'a');
-- A feedback row whose screenshot does not follow the '<id>.jpg' rule (kept: the check is NOT VALID).
insert into public.feedback (id, kind, message, screenshot_path)
values ('dddddddd-0000-0000-0000-000000000001', 'bug', 'legacy', 'Legacy-Name.JPG');
-- A SECURITY DEFINER function written without a search_path (0027 must pin one).
create or replace function public.legacy_definer_probe() returns integer language sql security definer as $$ select 1 $$;
-- An admin_* function added live that never checks the caller's role (0027 must not grant it to authenticated).
create or replace function public.admin_ungated_probe() returns integer language sql security definer as $$ select 1 $$;
-- One whose only role check is in a comment, and an extra overload of a reviewed name: neither is granted.
create or replace function public.admin_comment_probe() returns integer language plpgsql security definer as $$
begin
    -- if not public.is_admin() then raise exception 'Not an admin'; end if;
    return 1;
end $$;
create or replace function public.admin_list(extra integer) returns integer language sql security definer as $$ select extra $$;
-- A report filed with a clock far in the future (the old trigger trusted the client's time).
insert into kova_private.traffic_reports (id, user_id, kind, latitude, longitude, created_at)
values ('dddddddd-0000-0000-0000-00000000f001', '00000000-0000-0000-0000-0000000000d2', 'Hazard', 40.7, -74.0, now() + interval '30 days');
-- The Tower feature branch's digest schedule (supabase/digest-cron.sql before 0027), as production has it:
-- the run-history table in its first shape with a run whose response never got settled, the secret in
-- kova_private.settings, the old job function and both cron jobs. 0027 must keep the history, move the
-- secret into Vault, drop the old function and point the job at run_digest(). The old function posted to
-- the digest_url setting (falling back to production's URL); the stub reads that setting the same way.
create table kova_private.digest_runs (request_id bigint primary key, at timestamptz not null default now());
insert into kova_private.digest_runs (request_id, at) values (900001, now() - interval '2 days');
insert into kova_private.settings (key, value) values ('digest_secret', 'digest-from-settings')
on conflict (key) do update set value = excluded.value;
create function kova_private.run_tower_digest() returns void language plpgsql as $$ declare u text; begin select value into u from kova_private.settings where key = 'digest_url'; end $$;
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_tower_digest()');
select cron.schedule('tower-digest-settle', '*/10 * * * *', 'select kova_private.settle_digest_runs()');
-- The documented pre-0027 step: this environment's digest URL (0027 has no default).
insert into kova_private.settings (key, value) values ('digest_url', 'https://digest.example.test/functions/v1/tower-digest')
on conflict (key) do update set value = excluded.value;
-- An older or edited copy of the iOS forget_account_feedback that does not clear the request's claims (the
-- audit trigger would then log a preview of each deleted message). 0027 must replace it, not keep it.
create function kova_private.forget_account_feedback(target uuid) returns void
language plpgsql security definer set search_path = ''
as $$ begin delete from public.feedback f where f.user_id = target; end $$;
-- A feedback delete the 0004 audit trigger logged with a preview of the message (0027 removes the preview).
insert into public.admin_audit_log (actor, action, target_type, target_id, details)
values ('00000000-0000-0000-0000-0000000000d1', 'feedback_deleted', 'feedback', 'dddddddd-0000-0000-0000-0000000000f1', '{"kind": "bug", "preview": "pre-0027 private feedback text"}');
-- An inherited FOR ALL policy on feedback (polcmd '*'). It governs inserts too, and permissive policies are
-- OR'ed, so left in place it would let a report through without 0027's screenshot-ownership check. 0027 drops
-- every inherited insert-capable policy, this one included.
create policy "Legacy feedback access" on public.feedback for all to anon, authenticated using (true) with check (true);
