-- Permit a paid_review order to be fulfilled after every associated Refund has
-- definitively failed/canceled and an administrator has reconciled those
-- exact Refund incidents. Successful/pending refunds and all disputes remain
-- hard stops. A purchase-generation mismatch alone can mean the purchase kill
-- switch changed after the order was created; server-side Stripe Refund and
-- PaymentIntent checks still verify the original order. This does not
-- automatically refund or claw back any coins.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.payment_orders') IS NULL
     OR to_regclass('public.coin_transactions') IS NULL
     OR to_regclass('public.stripe_payment_incidents') IS NULL
     OR to_regclass('public.stripe_account_financial_holds') IS NULL
     OR to_regclass('public.stripe_coin_order_reversals') IS NULL
     OR to_regclass('public.stripe_paid_review_recovery_actions') IS NULL THEN
    RAISE EXCEPTION 'Paid-review failed-Refund recovery prerequisites are missing';
  END IF;
END;
$preflight$;

-- Called only inside the paid_review fulfillment transaction after Stripe API
-- verification and after the remaining purchase coins have been credited.
CREATE OR REPLACE FUNCTION public.complete_paid_review_fulfillment_hold(
  p_order_id uuid,
  p_admin_line_user_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_blocked boolean;
BEGIN
  SELECT payer_user_id INTO v_user_id
  FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase';
  IF v_user_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL THEN
    RAISE EXCEPTION 'paid_review fulfillment hold target is invalid';
  END IF;
  IF EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
    WHERE r.payment_order_id=p_order_id
      AND (r.debt_remaining>0 OR r.target_coin_amount<>r.reversed_coin_amount)) THEN
    RAISE EXCEPTION 'paid_review fulfillment cannot clear an unsettled coin reversal';
  END IF;
  UPDATE public.stripe_coin_order_reversals
  SET unfulfilled_paid_amount_jpy=0, updated_at=now()
  WHERE payment_order_id=p_order_id
    AND debt_remaining=0 AND target_coin_amount=reversed_coin_amount;

  SELECT
    EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
      JOIN public.payment_orders po ON po.id=i.payment_order_id
      WHERE po.payer_user_id=v_user_id AND i.financial_status<>'reconciled')
    OR EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
      WHERE r.payer_user_id=v_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
    OR EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
      WHERE h.user_id=v_user_id AND h.is_active=true
        AND h.reason NOT IN ('stripe_payment_incident','legacy_stripe_payment_incident',
          'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'))
  INTO v_blocked;

  INSERT INTO public.stripe_account_financial_holds AS existing(
    user_id,is_active,reason,updated_at,released_at,released_by_line_user_id
  ) VALUES (
    v_user_id,v_blocked,'stripe_paid_review_recovery',now(),
    CASE WHEN v_blocked THEN NULL ELSE now() END,
    CASE WHEN v_blocked THEN NULL ELSE p_admin_line_user_id END
  )
  ON CONFLICT (user_id) DO UPDATE SET
    is_active=EXCLUDED.is_active,
    reason=CASE WHEN existing.reason IN (
      'stripe_payment_incident','legacy_stripe_payment_incident',
      'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
    ) THEN EXCLUDED.reason ELSE existing.reason END,
    updated_at=now(),released_at=EXCLUDED.released_at,
    released_by_line_user_id=EXCLUDED.released_by_line_user_id;
END;
$function$;
ALTER FUNCTION public.complete_paid_review_fulfillment_hold(uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.complete_paid_review_fulfillment_hold(uuid,text) FROM PUBLIC,anon,authenticated,service_role;

DO $patch_failed_refund_incident_reconciliation$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean)');
  v_def text;
  v_old text := $old$  IF v_incident.incident_type LIKE 'refund:%'
     OR v_incident.incident_type LIKE 'dispute:%'
     OR v_incident.incident_type LIKE 'charge_refunded:%'
     OR v_incident.incident_type LIKE 'refund_reconciliation:%'
     OR v_incident.incident_type LIKE 'dispute_reconciliation:%'
     OR (v_incident.incident_type LIKE 'checkout_reconciliation:%'
       AND COALESCE(v_incident.details ->> 'session_identity_mismatch','false') = 'true') THEN$old$;
  v_new text := $new$  IF (v_incident.incident_type LIKE 'refund:%'
       AND COALESCE(v_incident.details ->> 'object_status','') NOT IN ('failed','canceled'))
     OR (v_incident.incident_type LIKE 'refund_reconciliation:%'
       AND NOT (COALESCE(v_incident.details ->> 'object_status','') IN ('failed','canceled')
         AND left(COALESCE(v_incident.details ->> 'stripe_object_id',''),3) = 're_'
         AND COALESCE(v_incident.details ->> 'session_identity_mismatch','true') = 'false'))
     OR v_incident.incident_type LIKE 'dispute:%'
     OR v_incident.incident_type LIKE 'charge_refunded:%'
     OR v_incident.incident_type LIKE 'dispute_reconciliation:%'
     OR (v_incident.incident_type LIKE 'checkout_reconciliation:%'
       AND COALESCE(v_incident.details ->> 'session_identity_mismatch','false') = 'true') THEN$new$;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'reconcile_stripe_payment_incident_financially(uuid,text,text,boolean) is missing';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def) > 0 THEN
    RAISE EXCEPTION 'Failed/canceled Refund incident reconciliation already installed; inspect migration history';
  END IF;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Incident reconciliation function differs from audited V48 contract; stop for manual review';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END;
$patch_failed_refund_incident_reconciliation$;

DO $patch_paid_review_failed_refund_recovery$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$      AND (i.financial_status <> 'reconciled'
        OR i.incident_type LIKE 'refund:%'
        OR i.incident_type LIKE 'dispute:%'
        OR i.incident_type LIKE 'charge_refunded:%'
        OR i.incident_type LIKE 'refund_reconciliation:%'
        OR i.incident_type LIKE 'dispute_reconciliation:%'
        OR (i.incident_type LIKE 'checkout_reconciliation:%'
          AND COALESCE(i.details ->> 'session_identity_mismatch','false') = 'true'))$old$;
  v_new text := $new$      AND (i.financial_status <> 'reconciled'
        OR (i.incident_type LIKE 'refund:%'
          AND COALESCE(i.details ->> 'object_status','') NOT IN ('failed','canceled'))
        OR (i.incident_type LIKE 'refund_reconciliation:%'
          AND NOT (COALESCE(i.details ->> 'object_status','') IN ('failed','canceled')
            AND left(COALESCE(i.details ->> 'stripe_object_id',''),3) = 're_'
            AND COALESCE(i.details ->> 'session_identity_mismatch','true') = 'false'))
        OR i.incident_type LIKE 'dispute:%'
        OR i.incident_type LIKE 'charge_refunded:%'
        OR i.incident_type LIKE 'dispute_reconciliation:%'
        OR (i.incident_type LIKE 'checkout_reconciliation:%'
          AND COALESCE(i.details ->> 'session_identity_mismatch','false') = 'true'))$new$;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'release_stripe_paid_review_order(uuid,text,text) is missing';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def) > 0 THEN
    RAISE EXCEPTION 'Paid-review failed/canceled Refund recovery already installed; inspect migration history';
  END IF;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Paid-review recovery function differs from audited V48 contract; stop for manual review';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END;
$patch_paid_review_failed_refund_recovery$;

DO $patch_paid_order_ledger_verification$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$  IF v_order.status='paid' THEN
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');
    RETURN jsonb_build_object('success',true,'alreadyProcessed',true,'status','paid');
  END IF;$old$;
  v_new text := $new$  IF v_order.status='paid' THEN
    v_key := 'stripe_purchase:' || v_order.id::text;
    SELECT * INTO v_existing FROM public.coin_transactions WHERE idempotency_key=v_key FOR UPDATE;
    IF NOT FOUND OR v_existing.user_id IS DISTINCT FROM v_order.payer_user_id
       OR v_existing.amount IS DISTINCT FROM v_order.coin_amount
       OR v_existing.transaction_type IS DISTINCT FROM 'purchase_credit' THEN
      RETURN jsonb_build_object('success',false,'errorMessage','paid注文に一致するコイン付与履歴がありません。台帳を個別照合してください');
    END IF;
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');
    RETURN jsonb_build_object('success',true,'alreadyProcessed',true,'status','paid');
  END IF;$new$;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'release_stripe_paid_review_order(uuid,text,text) is missing';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def) > 0 THEN
    RAISE EXCEPTION 'Paid-order ledger verification already installed; inspect migration history';
  END IF;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Paid-review recovery paid-status branch differs from audited V48 contract; stop for manual review';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END;
$patch_paid_order_ledger_verification$;

DO $patch_paid_review_unfulfilled_hold_gate$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$  IF EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
    WHERE h.user_id=v_order.payer_user_id AND h.is_active=true) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入者アカウントに未解除の金融holdがあります');
  END IF;$old$;
  v_new text := $new$  IF EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
    JOIN public.payment_orders po ON po.id=i.payment_order_id
    WHERE po.payer_user_id=v_order.payer_user_id
      AND po.id<>v_order.id AND i.financial_status<>'reconciled')
     OR EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
       WHERE r.payer_user_id=v_order.payer_user_id AND r.payment_order_id<>v_order.id
         AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
     OR EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
       WHERE r.payment_order_id=v_order.id
         AND (r.debt_remaining>0 OR r.target_coin_amount<>r.reversed_coin_amount)) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入者アカウントに別の未照合決済事故またはコイン債務があります');
  END IF;
  IF EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
    WHERE h.user_id=v_order.payer_user_id AND h.is_active=true)
     AND (NOT EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
       WHERE r.payment_order_id=v_order.id AND r.unfulfilled_paid_amount_jpy>0
         AND r.debt_remaining=0 AND r.target_coin_amount=r.reversed_coin_amount)
       OR EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
         WHERE h.user_id=v_order.payer_user_id AND h.is_active=true
           AND h.reason NOT IN ('stripe_payment_incident','legacy_stripe_payment_incident',
             'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'))) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入者アカウントに未解除の金融holdがあります');
  END IF;$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'release_stripe_paid_review_order(uuid,text,text) is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'paid_review hold gate already patched'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'paid_review hold gate differs from audited V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_paid_review_unfulfilled_hold_gate$;

DO $patch_paid_review_existing_credit_hold_refresh$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$    UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
    WHERE id=v_order.id;
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');$old$;
  v_new text := $new$    UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
    WHERE id=v_order.id;
    PERFORM public.complete_paid_review_fulfillment_hold(v_order.id,p_admin_line_user_id);
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'release_stripe_paid_review_order(uuid,text,text) is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'paid_review existing-credit hold refresh already patched'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'paid_review existing-credit branch differs from audited V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_paid_review_existing_credit_hold_refresh$;

DO $patch_paid_review_new_credit_hold_refresh$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$  UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
  WHERE id=v_order.id;
  INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
  VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'credited');$old$;
  v_new text := $new$  UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
  WHERE id=v_order.id;
  PERFORM public.complete_paid_review_fulfillment_hold(v_order.id,p_admin_line_user_id);
  INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
  VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'credited');$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'release_stripe_paid_review_order(uuid,text,text) is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'paid_review new-credit hold refresh already patched'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'paid_review new-credit branch differs from audited V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_paid_review_new_credit_hold_refresh$;

COMMIT;
