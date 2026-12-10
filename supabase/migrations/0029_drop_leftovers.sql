-- 0029: removes two leftover functions found in production on 2026-12-10, after 0027 and 0028. Re-runnable.
--
-- Neither is called by Tower, the apps or any job, and nothing in the database depends on them (no pg_depend
-- entry, cron job, policy, view or trigger; checked in production before this was written). 0027 already
-- reports both as "waiting for review" and grants them to nobody but the service role; this removes them.
--
--   public.admin_clear_error_group(text, text, timestamptz): 0022's clear-by-time version. 0023 replaced it with
--     admin_clear_error_group(text, text, bigint[]) (clear by the report ids Tower showed) and drops it, but
--     production still had it. Tower calls only the bigint[] version (js/api.js clearErrorGroup), which stays.
--   public.tmp_import_tree_peaks(text, jsonb): the token-guarded loader that kova-maps
--     supabase/imports/tree_peaks.py creates by hand for an import and says to drop when done (last import
--     2026-11-14). A later import creates it again from that script's instructions.
--
-- No cascade: if anything did depend on one of them, the drop fails and the transaction changes nothing.
-- `drop function if exists` matches exact argument types, so a copy with a different signature would be left
-- alone silently. After applying, re-run supabase/staging/checks.sql: its "waiting for review" row must no
-- longer list either function.
-- No rollback file: re-creating dead code is not a fix. The definitions stay in 0022 and in tree_peaks.py.
begin;

drop function if exists public.admin_clear_error_group(text, text, timestamptz);
drop function if exists public.tmp_import_tree_peaks(text, jsonb);

commit;
