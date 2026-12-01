-- READ ONLY: verify migration 20261130_004 after applying.
SELECT pg_get_functiondef('public.cancel_lesson_application_with_refund(uuid,uuid)'::regprocedure)
  LIKE '%成立済みレッスンの手数料snapshotがありません%' AS missing_snapshot_fails_closed,
  pg_get_functiondef('public.cancel_lesson_application_with_refund(uuid,uuid)'::regprocedure)
  LIKE '%v_snapshot_fee_coins%' AS fee_amount_is_checked;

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
