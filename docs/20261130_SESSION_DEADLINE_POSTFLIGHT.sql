-- READ ONLY: run after the session deadline constraint migration.
SELECT conname, pg_get_constraintdef(oid) AS constraint_definition
FROM pg_constraint
WHERE conrelid = 'public.performance_requests'::regclass
  AND conname = 'performance_requests_session_deadline_on_date';

SELECT count(*) AS existing_deadline_violations
FROM public.performance_requests
WHERE NOT (
  application_deadline < performance_date
  OR (request_type = 'session' AND application_deadline = performance_date)
);
