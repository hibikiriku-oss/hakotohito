-- Hakotohito: database-level guard for paid performance requests.
-- Paid requests (reward > 0) may target amateur/pro only; beginner is rejected.
-- This complements the create/edit APIs and prevents direct-write bypasses.
-- ARTIFACT ONLY: run the included read-only preflight before applying.

BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.performance_requests') IS NULL THEN
    RAISE EXCEPTION 'Required table public.performance_requests is missing.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'performance_requests' AND column_name = 'reward'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'performance_requests' AND column_name = 'target_levels'
  ) THEN
    RAISE EXCEPTION 'Required reward/target_levels columns are missing from performance_requests.';
  END IF;
  IF to_regprocedure('public.enforce_paid_performance_request_levels()') IS NOT NULL THEN
    RAISE EXCEPTION 'enforce_paid_performance_request_levels already exists; inspect before reapplying.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid = 'public.performance_requests'::regclass
      AND tgname = 'trg_paid_performance_request_beginner_guard'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION 'Paid-request beginner guard trigger already exists; inspect before reapplying.';
  END IF;
END;
$preflight$;

CREATE FUNCTION public.enforce_paid_performance_request_levels()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO pg_catalog, public, pg_temp
AS $function$
BEGIN
  IF COALESCE(NEW.reward, 0) > 0
     AND (
       COALESCE(cardinality(NEW.target_levels), 0) = 0
       OR EXISTS (
         SELECT 1
         FROM unnest(NEW.target_levels) AS target(level)
         WHERE target.level IS NULL
            OR lower(btrim(target.level)) NOT IN (
           'amateur', 'アマチュア', 'pro', 'プロ', 'プロフェッショナル'
         )
       )
     ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = '謝礼ありの案件では初心者を募集対象にできません。アマチュア・プロから選択してください。';
  END IF;
  RETURN NEW;
END;
$function$;

ALTER FUNCTION public.enforce_paid_performance_request_levels() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.enforce_paid_performance_request_levels() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.enforce_paid_performance_request_levels() TO service_role;

CREATE TRIGGER trg_paid_performance_request_beginner_guard
BEFORE INSERT OR UPDATE OF reward, target_levels
ON public.performance_requests
FOR EACH ROW
EXECUTE FUNCTION public.enforce_paid_performance_request_levels();

NOTIFY pgrst, 'reload schema';
COMMIT;
