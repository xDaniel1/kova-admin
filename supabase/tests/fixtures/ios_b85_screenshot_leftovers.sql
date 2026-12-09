-- What the current iOS schema (kova-maps supabase/schema.sql, Build 85) leaves when it is applied before 0027,
-- for an older copy of it (fixtures/ios_schema.sql predates both): the signed-out screenshot helper
-- kova_policy.feedback_screenshot_proven_anonymous(text, uuid) and the stand-alone upload limit, the
-- kova_limit_screenshot_uploads trigger on storage.objects. Each is created only when missing, so a current copy
-- (IOS_SCHEMA=<path>) is left exactly as the iOS file made it. run.sh applies this right after the full iOS
-- schema and then checks that 0027 removes both without a warning, and that the trigger stays gone after the
-- rollback. Bodies: the iOS definitions, shortened (they are dropped unused).
do $leftovers$ begin
    if to_regprocedure('kova_policy.feedback_screenshot_proven_anonymous(text,uuid)') is null then
        create schema if not exists kova_policy;
        create function kova_policy.feedback_screenshot_proven_anonymous(object_name text, feedback_id uuid)
        returns boolean language plpgsql stable security definer set search_path = ''
        as $fn$ begin
            return object_name is not null and feedback_id is not null and object_name = lower(feedback_id::text) || '.jpg';
        end $fn$;
        revoke all on function kova_policy.feedback_screenshot_proven_anonymous(text, uuid) from public;
        grant execute on function kova_policy.feedback_screenshot_proven_anonymous(text, uuid) to anon, authenticated;
    end if;
    if to_regprocedure('kova_private.limit_feedback_screenshot_uploads()') is null then
        create function kova_private.limit_feedback_screenshot_uploads()
        returns trigger language plpgsql volatile security definer set search_path = ''
        as $fn$ begin
            if new.bucket_id is distinct from 'feedback-screenshots'
               or to_regprocedure('kova_private.guard_screenshot_upload()') is not null then
                return new;
            end if;
            return new;
        end $fn$;
        revoke all on function kova_private.limit_feedback_screenshot_uploads() from public, anon, authenticated;
    end if;
    if not exists (select 1 from pg_trigger where tgrelid = 'storage.objects'::regclass and tgname = 'kova_limit_screenshot_uploads') then
        create trigger kova_limit_screenshot_uploads before insert on storage.objects
            for each row when (new.bucket_id = 'feedback-screenshots')
            execute function kova_private.limit_feedback_screenshot_uploads();
    end if;
end $leftovers$;
