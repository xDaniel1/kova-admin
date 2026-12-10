-- Schedules the tower-digest Edge Function every day at 13:00 UTC (8 or 9 AM New York), and the job that
-- records each run's outcome for Tower's Admins page (Daily digest -> Recent sends) every 10 minutes.
-- Migration 0027 already does this when pg_cron is installed; run this file only if pg_cron was enabled
-- after 0027, or to put the jobs back. Requires pg_cron, pg_net and Vault (Database -> Extensions),
-- migration 0027 (kova_private.run_digest, kova_private.settle_digest_runs, kova_private.digest_runs), and
-- the function deployed with DIGEST_SECRET set, and kova_private.settings 'digest_url' naming THIS project's
-- tower-digest function (there is no default, so a staging project never posts to production).
--
-- The secret lives in Vault, not in the job: cron.job and cron.job_run_details are readable by anyone with
-- SQL access and keep every command they ran. 0027 moves a secret the old schedule kept in
-- kova_private.settings into Vault. Otherwise store it once (same value as the function's DIGEST_SECRET),
-- typing the value in the SQL editor rather than saving it in a file:
--   select vault.create_secret('<DIGEST_SECRET>', 'digest_secret');
-- To rotate: set the new DIGEST_SECRET on the function, then
--   select vault.update_secret((select id from vault.secrets where name = 'digest_secret'), '<new secret>');
-- A run with no secret in Vault is recorded as "Not sent" on Recent sends. Rerunnable.
create extension if not exists pg_cron;
create extension if not exists pg_net;
-- Schedules both jobs (and clears old runs that carried the secret). It first inspects any existing
-- tower-digest job and unschedules it, with a WARNING and a "Not sent" entry, when digest_url is not set,
-- or, while a plaintext digest_secret remains, when the job does not post to digest_url. It schedules the
-- Vault-only runner only once the plaintext secret is gone and digest_url is set:
--   insert into kova_private.settings (key, value) values ('digest_url', 'https://<this project ref>.supabase.co/functions/v1/tower-digest')
--   on conflict (key) do update set value = excluded.value;
select kova_private.schedule_digest();
