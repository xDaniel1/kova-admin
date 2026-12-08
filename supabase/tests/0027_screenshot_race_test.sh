#!/usr/bin/env bash
# The Storage API commits metadata after its permission probe. Two simultaneous commits
# competing for the final slot of the signed-out pool must leave exactly one object and one quota record.
set -euo pipefail
q() { psql -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
first='00000000-0000-4000-8000-00000000f0c1.jpg'
second='00000000-0000-4000-8000-00000000f0c2.jpg'
# Leave the quota as it was found (empty), so the suite can run again on the same database afterwards.
cleanup() { q "truncate kova_private.screenshot_uploads;" >/dev/null
            q "delete from storage.objects where bucket_id = 'feedback-screenshots' and name in ('$first', '$second');" >/dev/null 2>&1 || true; }
trap cleanup EXIT
q "insert into storage.buckets (id, name) values ('feedback-screenshots', 'feedback-screenshots') on conflict do nothing;
   truncate kova_private.screenshot_uploads;
   insert into kova_private.screenshot_uploads (object_id, uploaded_at, owner_id)
   select gen_random_uuid(), clock_timestamp(), null from generate_series(1, 29);"
psql -X -q -v ON_ERROR_STOP=1 -c "begin;
    insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '$first');
    select pg_sleep(1.5);
    commit;" >/dev/null &
a=$!
sleep 0.4
if result="$(q "insert into storage.objects (bucket_id, name) values ('feedback-screenshots', '$second');" 2>&1)"; then
    wait "$a"
    echo "FAIL: two concurrent uploads used the final quota slot"
    exit 1
fi
wait "$a"
[[ "$result" == *"Screenshot upload limit reached"* ]]
[ "$(q "select count(*) from storage.objects where name in ('$first', '$second');")" = 1 ]
[ "$(q "select count(*) from kova_private.screenshot_uploads;")" = 30 ]
echo "ok - two screenshot uploads competing for the final slot leave one object and one charge"
