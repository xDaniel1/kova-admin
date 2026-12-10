-- The Build 85 iOS schema ends with checks that refuse Tower's 0008 traffic reports: a security_invoker view
-- with no security_barrier, over a kova_private.traffic_reports the browser roles hold grants on. On a Tower
-- database before 0027 the whole iOS file therefore rolls back; today it can only land there after 0027. To
-- still test "the full iOS schema first, then 0027" (its feedback policy and kova_policy helper, deletion RPCs
-- and orphan sweep in place when 0027 arrives), run.sh first puts the traffic reports in the state those checks
-- require (what 0027 or the iOS masking leaves: a barrier view, no browser grants on the base table) and then
-- applies the iOS file unmodified. Nothing else is changed.
alter view public.traffic_reports set (security_barrier = true);
revoke all on kova_private.traffic_reports from public, anon, authenticated;
