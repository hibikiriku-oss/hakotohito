-- Read-only preflight for migration 20261127_012.
-- SELECT/catalog inspection only. Do not apply migration 012 until the
-- function bodies match the audited V48 contract and the target environment
-- has been positively identified as the isolated Test project.

SELECT current_database() AS database_name,
       current_user AS database_role,
       inet_server_addr() AS server_address,
       current_setting('server_version') AS postgres_version;

SELECT to_regprocedure('public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean)')
         AS reconcile_incident_rpc,
       to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)')
         AS release_paid_review_rpc,
       to_regprocedure('public.complete_paid_review_fulfillment_hold(uuid,text)')
         AS complete_paid_review_hold_helper;

SELECT p.oid::regprocedure AS routine,
       pg_get_userbyid(p.proowner) AS owner,
       p.prosecdef AS security_definer,
       pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
WHERE p.oid IN (
  to_regprocedure('public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean)'),
  to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)')
)
ORDER BY p.oid::regprocedure::text;

SELECT i.incident_type,
       i.financial_status,
       COALESCE(i.details ->> 'object_status','<missing>') AS stripe_object_status,
       COUNT(*) AS incident_count
FROM public.stripe_payment_incidents i
WHERE i.incident_type LIKE 'refund:%'
GROUP BY i.incident_type, i.financial_status, COALESCE(i.details ->> 'object_status','<missing>')
ORDER BY i.incident_type, i.financial_status, stripe_object_status;

SELECT reason,is_active,COUNT(*) AS account_count
FROM public.stripe_account_financial_holds
GROUP BY reason,is_active
ORDER BY reason,is_active;

SELECT COUNT(*) AS reversal_order_count,
       COALESCE(SUM(debt_remaining),0) AS total_coin_debt,
       COALESCE(SUM(unfulfilled_paid_amount_jpy),0) AS total_unfulfilled_paid_jpy
FROM public.stripe_coin_order_reversals;

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname='public'
  AND tablename='stripe_paid_review_recovery_actions'
ORDER BY indexname;

-- Verify the expected old/new marker text manually in pg_get_functiondef output.
-- Do not use this preflight as evidence that migration 012 has been applied.
