-- Schedules the tower-digest Edge Function every day at 13:00 UTC (8 or 9 AM New York).
-- Requires pg_cron, pg_net and Vault (Database -> Extensions), migration 0027 (kova_private.run_digest),
-- and the function deployed with DIGEST_SECRET set.
--
-- The secret lives in Vault, not in the job: cron.job and cron.job_run_details are readable by anyone with
-- SQL access and keep every command they ran. Store it once (same value as the function's DIGEST_SECRET),
-- typing the value in the SQL editor rather than saving it in a file:
--   select vault.create_secret('<DIGEST_SECRET>', 'digest_secret');
-- To rotate: set the new DIGEST_SECRET on the function, then
--   select vault.update_secret((select id from vault.secrets where name = 'digest_secret'), '<new secret>');
create extension if not exists pg_cron;
create extension if not exists pg_net;
select cron.unschedule('tower-digest') where exists (select 1 from cron.job where jobname = 'tower-digest');
select cron.schedule('tower-digest', '0 13 * * *', 'select kova_private.run_digest()');
-- Old runs from before 0027 carried the secret in their command text:
delete from cron.job_run_details where command like '%x-digest-secret%';
