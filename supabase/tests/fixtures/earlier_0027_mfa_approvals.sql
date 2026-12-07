-- The shape an earlier revision of 0027 left behind (as on a staging rehearsal): approvals keyed to
-- auth.users and removed by an after-delete trigger on admin_users, plus an approval whose admin is gone.
-- The re-apply that follows must move the key to admin_users, drop the trigger and the orphan.
alter table kova_private.admin_mfa_approvals drop constraint if exists admin_mfa_approvals_user_id_fkey;
alter table kova_private.admin_mfa_approvals add constraint admin_mfa_approvals_user_id_fkey
    foreign key (user_id) references auth.users (id) on delete cascade;
create or replace function kova_private.drop_mfa_approvals()
returns trigger language plpgsql security definer set search_path = ''
as $$ begin
    delete from kova_private.admin_mfa_approvals a where a.user_id = old.user_id;
    return null;
end $$;
drop trigger if exists drop_mfa_approvals on public.admin_users;
create trigger drop_mfa_approvals after delete on public.admin_users for each row execute function kova_private.drop_mfa_approvals();
insert into auth.users (id, email) values ('00000000-0000-0000-0000-00000000e0a1', 'earlier-rev@kova.test') on conflict (id) do nothing;
insert into kova_private.admin_mfa_approvals (factor_id, user_id) values ('00000000-0000-0000-0000-00000000e0a2', '00000000-0000-0000-0000-00000000e0a1');
insert into kova_private.admin_mfa_approvals (factor_id, user_id) select '00000000-0000-0000-0000-00000000e0a3', user_id from public.admin_users limit 1;
-- And two-factor already required, with unconfirmed approvals whose factors are gone (stale): the re-apply
-- drops them and keeps two-factor required. A stale row never decides anything.
insert into kova_private.settings (key, value) values ('require_admin_mfa', 'true') on conflict (key) do update set value = 'true';
-- One owner who keeps access across the upgrade: a verified authenticator whose approval is confirmed. Without
-- such an owner the re-apply stops (checked separately in run.sh).
insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-00000000e0c1', 'keeps-access@kova.test', now() - interval '90 days') on conflict (id) do nothing;
insert into public.admin_users (user_id, role) values ('00000000-0000-0000-0000-00000000e0c1', 'owner') on conflict (user_id) do update set role = 'owner';
insert into auth.mfa_factors (id, user_id, friendly_name, status) values ('00000000-0000-0000-0000-00000000e0c2', '00000000-0000-0000-0000-00000000e0c1', 'kept phone', 'verified');
insert into kova_private.admin_mfa_approvals (factor_id, user_id, confirmed_at) values ('00000000-0000-0000-0000-00000000e0c2', '00000000-0000-0000-0000-00000000e0c1', now());
