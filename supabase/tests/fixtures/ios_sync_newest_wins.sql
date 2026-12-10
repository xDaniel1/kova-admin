-- The sync_snapshots part of the iOS schema (kova-maps supabase/schema.sql, the newest-wins contract shared
-- with the web's after-mobile migration and Android), for supabase/tests only. Copied verbatim from the line
-- "Synced places: the newest write wins" through the trigger; run.sh applies it before and after 0027 to
-- check that 0027 lands on the same contract in either order.
-- ---------------------------------------------------------------------------------------------
-- Synced places: the newest write wins in the database too, and the database issues `version`.
-- Matches kova-web supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql, so the web, Android and iOS share one contract:
-- - 40001: an older write than the stored row, or a different one at the same time. The app
--   treats it as a conflict: pull, apply its unsent edits to the server copy, push again.
-- - 23514: a time more than 5 minutes ahead of the database clock; DETAIL `server_time=<ISO>`.
--   The app retries once stamped max(server_time, pulled row + 1 ms), then asks the person to
--   fix the phone's clock and keeps the change pending.
-- - `version`: 1 on insert, +1 on every update that changes the row (an identical rewrite keeps
--   it); whatever a client sends is ignored. iOS writes `where version = <pulled>` (and
--   `updated_at = <pulled>`) and counts a write only when the row comes back one version on
--   holding exactly its time (`SupabaseBackend.push`).
-- An earlier draft of this file (never applied to production) used a `revision` column and a
-- `sync_snapshots_bump_revision` trigger; both are removed here if a test database has them.
-- ---------------------------------------------------------------------------------------------
drop trigger if exists sync_snapshots_bump_revision on public.sync_snapshots;
drop function if exists public.sync_snapshots_bump_revision();
alter table public.sync_snapshots drop column if exists revision;

alter table public.sync_snapshots add column if not exists version bigint not null default 1;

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

-- Keep Tower's size cap. Its touch trigger would rewrite a validated timestamp, and
-- the web's earlier version-only trigger is superseded by newest-wins.
drop trigger if exists sync_snapshots_touch on public.sync_snapshots;
drop trigger if exists sync_snapshots_version on public.sync_snapshots;
drop trigger if exists sync_snapshots_newest_wins on public.sync_snapshots;
-- Rows already stamped in the future (by a fast clock before this check existed) are brought back
-- to now, or no correct device could write until then. Done with the trigger off (it would refuse
-- moving a row's time back); the whole migration runs as one transaction in the SQL editor.
update public.sync_snapshots set updated_at = now(), version = version + 1 where updated_at > now() + interval '5 minutes';
create trigger sync_snapshots_newest_wins
    before insert or update on public.sync_snapshots
    for each row execute function public.sync_snapshots_newest_wins();
