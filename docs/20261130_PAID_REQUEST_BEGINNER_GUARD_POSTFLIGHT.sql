-- READ ONLY: run after the paid-request beginner guard migration is applied.
SELECT to_regprocedure('public.enforce_paid_performance_request_levels()') AS guard_function;

SELECT tgname, tgenabled, pg_get_triggerdef(oid) AS trigger_definition
FROM pg_trigger
WHERE tgrelid = 'public.performance_requests'::regclass
  AND NOT tgisinternal
  AND tgname = 'trg_paid_performance_request_beginner_guard';

SELECT count(*) AS remaining_paid_requests_needing_review
FROM public.performance_requests pr
WHERE COALESCE(pr.reward, 0) > 0
  AND (
    COALESCE(cardinality(pr.target_levels), 0) = 0
    OR EXISTS (
      SELECT 1 FROM unnest(pr.target_levels) AS target(level)
      WHERE target.level IS NULL
        OR lower(btrim(target.level)) NOT IN (
        'amateur', 'アマチュア', 'pro', 'プロ', 'プロフェッショナル'
      )
    )
  );
