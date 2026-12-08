-- The sync_snapshots contract iOS, Android and the web share (iOS supabase/schema.sql, kova-web after-mobile
-- 20261205150000_sync_snapshots_newest_wins.sql). run.sh runs this after every schema order it checks: an older
-- schema then 0027, 0027 then the iOS schema, the iOS schema plus an earlier 0027 revision's clamp then 0027,
-- and after the rollback and a re-apply. Everything is rolled back at the end.
\set ON_ERROR_STOP 1
\o /dev/null
begin;
create schema synctest;
create table synctest.results (n serial primary key, ok boolean not null, msg text not null);
create function synctest.ok(cond boolean, msg text) returns void language plpgsql as $$
begin
    insert into synctest.results (ok, msg) values (coalesce(cond, false), msg);
    if not coalesce(cond, false) then raise warning 'FAIL: %', msg; end if;
end $$;
-- Runs sql; true when it raised state (and, if given, a DETAIL matching detail_like).
create function synctest.raises(sql text, state text, detail_like text default null) returns boolean language plpgsql as $$
declare d text;
begin
    execute sql;
    return false;
exception when others then
    get stacked diagnostics d = pg_exception_detail;
    return sqlstate = state and (detail_like is null or coalesce(d, '') like detail_like);
end $$;

insert into auth.users (id, email, created_at) values ('00000000-0000-0000-0000-00000000c0c1', 'sync-contract@kova.test', now() - interval '3 days');

-- Shape: the version column, newest-wins as the only row trigger, and no clamp left behind.
select synctest.ok((select format_type(atttypid, atttypmod) = 'bigint' and attnotnull from pg_attribute
                     where attrelid = 'public.sync_snapshots'::regclass and attname = 'version' and not attisdropped),
                   'sync_snapshots.version exists, bigint not null');
select synctest.ok((select array_agg(tgname::text order by tgname) from pg_trigger where tgrelid = 'public.sync_snapshots'::regclass and not tgisinternal)
                   = array['sync_snapshots_newest_wins'], 'newest-wins is the only trigger on sync_snapshots (no clamp beside it)');
select synctest.ok(to_regprocedure('public.sync_snapshots_touch()') is null, 'the clamp function is gone');
select synctest.ok(not exists (select 1 from pg_attribute where attrelid = 'public.sync_snapshots'::regclass and attname = 'revision' and not attisdropped),
                   'no draft revision column');
select synctest.ok(exists (select 1 from pg_constraint where conrelid = 'public.sync_snapshots'::regclass and conname = 'sync_snapshots_size_cap'),
                   'Tower''s size cap stays');

-- Behaviour.
create temp table t0 as select now() as t;
insert into public.sync_snapshots (user_id, favorites, recents, updated_at, version)
values ('00000000-0000-0000-0000-00000000c0c1', '[]', '[]', (select t from t0) + interval '2 minutes', 99);
select synctest.ok((select version from public.sync_snapshots where user_id = '00000000-0000-0000-0000-00000000c0c1') = 1,
                   'insert: the database issues version 1, whatever the client sends');
select synctest.ok((select updated_at from public.sync_snapshots where user_id = '00000000-0000-0000-0000-00000000c0c1') = (select t from t0) + interval '2 minutes',
                   'insert: a time within the 5-minute allowance is kept exactly (never clamped)');
update public.sync_snapshots set favorites = '[{"title":"Home"}]', updated_at = (select t from t0) + interval '3 minutes', version = 50
 where user_id = '00000000-0000-0000-0000-00000000c0c1' and version = 1;
select synctest.ok((select version = 2 and updated_at = (select t from t0) + interval '3 minutes' from public.sync_snapshots where user_id = '00000000-0000-0000-0000-00000000c0c1'),
                   'update: +1 on a change, the client''s version ignored and its time kept');
update public.sync_snapshots set favorites = '[{"title":"Home"}]', updated_at = (select t from t0) + interval '3 minutes'
 where user_id = '00000000-0000-0000-0000-00000000c0c1';
select synctest.ok((select version from public.sync_snapshots where user_id = '00000000-0000-0000-0000-00000000c0c1') = 2,
                   'update: the same write again keeps the version');
select synctest.ok(synctest.raises($$update public.sync_snapshots set favorites = '[]', updated_at = (select t from t0) + interval '1 minute'
                                     where user_id = '00000000-0000-0000-0000-00000000c0c1'$$, '40001'),
                   'a stale (older) write raises 40001');
select synctest.ok(synctest.raises($$update public.sync_snapshots set favorites = '[{"title":"Work"}]', updated_at = (select t from t0) + interval '3 minutes'
                                     where user_id = '00000000-0000-0000-0000-00000000c0c1'$$, '40001'),
                   'a different copy at the same time raises 40001');
select synctest.ok(synctest.raises($$update public.sync_snapshots set favorites = '[]', updated_at = now() + interval '10 years'
                                     where user_id = '00000000-0000-0000-0000-00000000c0c1'$$, '23514', 'server_time=____-__-__T__:__:__.___Z'),
                   'a clock more than 5 minutes ahead raises 23514 with server_time= in the details');
select synctest.ok(synctest.raises($$insert into public.sync_snapshots (user_id, favorites, recents, updated_at)
                                     values ('00000000-0000-0000-0000-00000000c0c1', '[]', '[]', now() + interval '1 day')
                                     on conflict (user_id) do update set updated_at = excluded.updated_at$$, '23514', 'server_time=%'),
                   'an upsert from a fast clock is refused the same way');
select synctest.ok((select version = 2 and favorites = '[{"title":"Home"}]' from public.sync_snapshots where user_id = '00000000-0000-0000-0000-00000000c0c1'),
                   'refused writes change nothing');

\o
select (select count(*) from synctest.results where ok) as passed, (select count(*) from synctest.results where not ok) as failed;
select n, msg from synctest.results where not ok order by n;
do $$ begin
    if exists (select 1 from synctest.results where not ok) then raise exception '% sync contract test(s) failed', (select count(*) from synctest.results where not ok); end if;
end $$;
rollback;
