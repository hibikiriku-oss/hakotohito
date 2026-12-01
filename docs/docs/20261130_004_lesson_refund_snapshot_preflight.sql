-- READ ONLY: run against the intended Supabase project before applying migration 004.
SELECT
  to_regprocedure('public.cancel_lesson_application_with_refund(uuid,uuid)') IS NOT NULL AS lesson_cancel_rpc_exists,
  to_regclass('public.lesson_fee_snapshots') IS NOT NULL AS lesson_fee_snapshots_exists;

SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema='public' AND table_name='lesson_fee_snapshots'
  AND column_name IN ('lesson_application_id','fee_amount_coins','coin_transaction_id')
ORDER BY column_name;

SELECT pg_get_functiondef('public.cancel_lesson_application_with_refund(uuid,uuid)'::regprocedure)
WHERE to_regprocedure('public.cancel_lesson_application_with_refund(uuid,uuid)') IS NOT NULL;

-- Data integrity summary: zero-fee rows are valid only when they have no source transaction;
-- positive-fee rows must point to a negative lesson_match_fee transaction.
SELECT
  COUNT(*) FILTER (WHERE s.fee_amount_coins = 0 AND s.coin_transaction_id IS NULL) AS valid_zero_fee_snapshots,
  COUNT(*) FILTER (WHERE s.fee_amount_coins > 0 AND s.coin_transaction_id IS NULL) AS missing_source_for_charged_fee,
  COUNT(*) FILTER (WHERE s.fee_amount_coins = 0 AND s.coin_transaction_id IS NOT NULL) AS unexpected_source_for_zero_fee,
  COUNT(*) FILTER (WHERE s.coin_transaction_id IS NOT NULL AND (
    ct.id IS NULL OR ct.amount >= 0 OR ct.transaction_type <> 'lesson_match_fee'
    OR ct.idempotency_key <> 'lesson_match_fee:' || s.lesson_application_id::text
  )) AS mismatched_source_transactions
FROM public.lesson_fee_snapshots s
LEFT JOIN public.coin_transactions ct ON ct.id=s.coin_transaction_id;

-- Matched lessons missing a snapshot must be reviewed; migration makes cancellation fail closed.
SELECT COUNT(*) AS matched_lessons_without_snapshot
FROM public.lesson_applications la
LEFT JOIN public.lesson_fee_snapshots s ON s.lesson_application_id=la.id
WHERE la.status='matched' AND s.lesson_application_id IS NULL;
