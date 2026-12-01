-- Hakotohito: allow session application deadline on the event date.
-- Other request types must continue to close before the performance date.
-- ARTIFACT ONLY: apply only after the read-only preflight confirms the current constraint.

BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.performance_requests') IS NULL THEN
    RAISE EXCEPTION 'Required table public.performance_requests is missing.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.performance_requests'::regclass
      AND conname = 'performance_requests_deadline_before_performance'
  ) THEN
    RAISE EXCEPTION 'Expected existing deadline constraint is missing; inspect current schema.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.performance_requests'::regclass
      AND conname = 'performance_requests_session_deadline_on_date'
  ) THEN
    RAISE EXCEPTION 'New session deadline constraint already exists; inspect current schema.';
  END IF;
END;
$preflight$;

ALTER TABLE public.performance_requests
  DROP CONSTRAINT performance_requests_deadline_before_performance;

ALTER TABLE public.performance_requests
  ADD CONSTRAINT performance_requests_session_deadline_on_date
  CHECK (
    application_deadline < performance_date
    OR (
      request_type = 'session'
      AND application_deadline = performance_date
    )
  );

COMMIT;
