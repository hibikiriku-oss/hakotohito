-- Final Stripe/cancellation audit fixes:
-- 1) Distinguish actual internal coin credits from deferred refund liabilities.
-- 2) Fence payment-order refund status updates against out-of-order webhooks.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $fix_deferred_refund_result$
DECLARE
  v_oid oid := to_regprocedure('public.refund_coin_transaction(uuid,text)');
  v_def text;
  v_old text := $old$  IF v_amount::bigint > 2147483647 OR v_new_balance > 2147483647 THEN
    INSERT INTO public.coin_refund_liabilities(source_transaction_id,user_id,amount,reason)
    VALUES (v_source.id,v_source.user_id,v_amount::integer,left(p_reason,250))
    ON CONFLICT (source_transaction_id) DO NOTHING;
    RETURN jsonb_build_object('success',true,'alreadyRefunded',false,'refundPending',true,
      'refundAmount',v_amount,'balanceAfter',v_balance,'refundLiabilityPending',true);
  END IF;$old$;
  v_new text := $new$  IF v_amount::bigint > 2147483647 OR v_new_balance > 2147483647 THEN
    IF v_amount::bigint > 2147483647 THEN
      RAISE EXCEPTION 'Deferred refund amount exceeds the supported integer ledger range; manual reconciliation required' USING ERRCODE='22003';
    END IF;
    INSERT INTO public.coin_refund_liabilities(source_transaction_id,user_id,amount,reason)
    VALUES (v_source.id,v_source.user_id,v_amount::integer,left(p_reason,250))
    ON CONFLICT (source_transaction_id) DO NOTHING;
    RETURN jsonb_build_object('success',true,'alreadyRefunded',false,'refundPending',true,
      'refundAmount',0,'refundPendingAmount',v_amount,'balanceAfter',v_balance,'refundLiabilityPending',true);
  END IF;$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'refund_coin_transaction(uuid,text) is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN
    RAISE EXCEPTION 'Deferred refund result semantics already installed; inspect migration history';
  END IF;
  IF position(v_old IN v_def)=0 THEN
    RAISE EXCEPTION 'refund_coin_transaction deferred-refund block differs from expected V48 remediation contract';
  END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$fix_deferred_refund_result$;

ALTER TABLE public.payment_orders
  ADD COLUMN IF NOT EXISTS stripe_refund_last_event_id text;

CREATE OR REPLACE FUNCTION public.apply_stripe_coin_order_refund_event(
  p_order_id uuid,
  p_payment_intent_id text,
  p_refunded_amount_jpy bigint,
  p_charge_amount_jpy bigint,
  p_event_created bigint,
  p_event_id text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_order public.payment_orders%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000,20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_payment_intent_id),'') IS NULL
     OR p_refunded_amount_jpy IS NULL OR p_refunded_amount_jpy<=0
     OR p_charge_amount_jpy IS NULL OR p_charge_amount_jpy<=0
     OR p_refunded_amount_jpy>p_charge_amount_jpy
     OR p_event_created IS NULL OR p_event_created<0
     OR NULLIF(btrim(p_event_id),'') IS NULL THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Stripe返金イベント情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND OR v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id
     OR v_order.amount_jpy IS DISTINCT FROM p_charge_amount_jpy THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金イベントと購入注文の識別情報・金額が一致しません');
  END IF;
  IF v_order.status NOT IN ('pending','paid','paid_review','partially_refunded','refunded') THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金イベントを反映できない注文状態です');
  END IF;
  IF v_order.stripe_refund_last_event_created IS NOT NULL THEN
    IF p_event_created < v_order.stripe_refund_last_event_created THEN
      RETURN jsonb_build_object('success',true,'staleEvent',true,'status',v_order.status);
    ELSIF p_event_created = v_order.stripe_refund_last_event_created THEN
      IF p_event_id = v_order.stripe_refund_last_event_id THEN
        RETURN jsonb_build_object('success',true,'alreadyProcessed',true,'status',v_order.status);
      END IF;
      RETURN jsonb_build_object('success',true,'ambiguousOrdering',true,'status',v_order.status);
    END IF;
  END IF;
  UPDATE public.payment_orders SET
    stripe_refund_amount_jpy=p_refunded_amount_jpy,
    stripe_refund_last_event_created=p_event_created,
    stripe_refund_last_event_id=p_event_id,
    status=CASE
      WHEN status IN ('pending','paid_review') THEN status
      WHEN p_refunded_amount_jpy>=amount_jpy THEN 'refunded'
      ELSE 'partially_refunded'
    END,
    updated_at=now()
  WHERE id=p_order_id;
  RETURN jsonb_build_object('success',true,'staleEvent',false,'status',
    (SELECT status FROM public.payment_orders WHERE id=p_order_id));
END;
$function$;
ALTER FUNCTION public.apply_stripe_coin_order_refund_event(uuid,text,bigint,bigint,bigint,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.apply_stripe_coin_order_refund_event(uuid,text,bigint,bigint,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.apply_stripe_coin_order_refund_event(uuid,text,bigint,bigint,bigint,text) TO service_role;

COMMIT;
