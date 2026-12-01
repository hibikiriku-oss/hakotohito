-- READ ONLY: inspect before applying 20261130_002_paid_request_beginner_guard.sql.
SELECT to_regclass('public.performance_requests') AS performance_requests_table,
       to_regprocedure('public.enforce_paid_performance_request_levels()') AS guard_function;

SELECT column_name, data_type, udt_name
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'performance_requests'
  AND column_name IN ('reward', 'target_levels')
ORDER BY column_name;

SELECT tgname, tgenabled, pg_get_triggerdef(oid) AS trigger_definition
FROM pg_trigger
WHERE tgrelid = 'public.performance_requests'::regclass
  AND NOT tgisinternal
  AND tgname = 'trg_paid_performance_request_beginner_guard';

-- Count any pre-existing paid requests whose target list is empty or includes
-- a level other than amateur/pro. Review only; this query makes no changes.
SELECT count(*) AS legacy_paid_requests_needing_review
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
