-- What an earlier 0027 revision (fa79fc9 and before) installed on sync_snapshots: a clamp trigger that ran
-- after the iOS newest-wins trigger (alphabetical order) and rewrote the validated updated_at to now().
-- run.sh puts it back beside newest-wins (iOS schema, then the earlier 0027) and checks that 0027 removes it.
create or replace function public.sync_snapshots_touch()
returns trigger language plpgsql set search_path = ''
as $$ begin
    new.updated_at := least(coalesce(new.updated_at, now()), now());
    return new;
end $$;
drop trigger if exists sync_snapshots_touch on public.sync_snapshots;
create trigger sync_snapshots_touch before insert or update on public.sync_snapshots for each row execute function public.sync_snapshots_touch();
