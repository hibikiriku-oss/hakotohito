-- Serialize administrator Refund verification with webhook incident writes and
-- wallet reconciliation. Also require both Session and purchase-generation
-- identity to match before failed/canceled fallback Refund incidents can clear.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

CREATE OR REPLACE FUNCTION public.record_stripe_refund_verification(
  p_incident_id uuid,
  p_expected_stripe_event_id text,
  p_expected_stripe_event_created bigint,
  p_refund_id text,
  p_payment_intent_id text,
  p_refund_status text,
  p_refund_amount bigint,
  p_currency text
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_incident public.stripe_payment_incidents%ROWTYPE;
  v_order public.payment_orders%ROWTYPE;
  v_fallback boolean := false;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_incident_id IS NULL
     OR NULLIF(btrim(COALESCE(p_expected_stripe_event_id,'')),'') IS NULL
     OR p_expected_stripe_event_created IS NULL OR p_expected_stripe_event_created < 0
     OR NULLIF(btrim(COALESCE(p_refund_id,'')),'') IS NULL OR left(p_refund_id,3)<>'re_'
     OR NULLIF(btrim(COALESCE(p_payment_intent_id,'')),'') IS NULL
     OR p_refund_status IS NULL OR p_refund_status NOT IN ('failed','canceled')
     OR p_refund_amount IS NULL OR p_refund_amount<=0
     OR lower(COALESCE(p_currency,''))<>'jpy' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund確認情報が不正です');
  END IF;

  SELECT * INTO v_incident FROM public.stripe_payment_incidents
  WHERE id=p_incident_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund incidentが見つかりません');
  END IF;
  v_fallback := v_incident.incident_type LIKE 'refund_reconciliation:%';
  IF v_incident.stripe_event_id IS DISTINCT FROM p_expected_stripe_event_id
     OR v_incident.stripe_event_created IS DISTINCT FROM p_expected_stripe_event_created THEN
    RETURN jsonb_build_object('success',false,'errorMessage','確認中にStripeイベントが更新されました。最新状態を再取得してください');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=v_incident.payment_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND OR v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refundと購入注文のPaymentIntentが一致しません');
  END IF;

  IF v_incident.incident_type IS DISTINCT FROM ('refund:'||p_refund_id)
     AND NOT (v_fallback AND v_incident.details->>'stripe_object_id'=p_refund_id
       AND v_incident.details->>'actual_payment_intent_id'=p_payment_intent_id
       AND COALESCE((v_incident.details->>'session_identity_mismatch')::boolean,true)=false
       AND COALESCE((v_incident.details->>'purchase_generation_mismatch')::boolean,true)=false) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund incidentの対象IDまたは購入identityが一致しません');
  END IF;

  IF v_incident.details ? 'actual_amount'
     AND NULLIF(v_incident.details->>'actual_amount','') IS NOT NULL
     AND (v_incident.details->>'actual_amount')::bigint IS DISTINCT FROM p_refund_amount THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund金額がWebhook記録とStripe最新状態で一致しません');
  END IF;
  IF v_incident.details ? 'actual_currency'
     AND NULLIF(v_incident.details->>'actual_currency','') IS NOT NULL
     AND lower(v_incident.details->>'actual_currency') IS DISTINCT FROM 'jpy' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund通貨がWebhook記録と一致しません');
  END IF;

  IF v_incident.details ? 'actual_amount'
     AND NULLIF(v_incident.details->>'actual_amount','') IS NOT NULL
     AND (v_incident.details->>'actual_amount')::bigint IS DISTINCT FROM p_refund_amount THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund金額がWebhook記録とStripe最新状態で一致しません');
  END IF;
  IF v_incident.details ? 'actual_currency'
     AND NULLIF(v_incident.details->>'actual_currency','') IS NOT NULL
     AND lower(v_incident.details->>'actual_currency') IS DISTINCT FROM 'jpy' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund通貨がWebhook記録と一致しません');
  END IF;

  IF v_incident.details ? 'actual_amount'
     AND NULLIF(v_incident.details->>'actual_amount','') IS NOT NULL
     AND (v_incident.details->>'actual_amount')::bigint IS DISTINCT FROM p_refund_amount THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund金額がWebhook記録とStripe最新状態で一致しません');
  END IF;
  IF v_incident.details ? 'actual_currency'
     AND NULLIF(v_incident.details->>'actual_currency','') IS NOT NULL
     AND lower(v_incident.details->>'actual_currency') IS DISTINCT FROM 'jpy' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Refund通貨がWebhook記録と一致しません');
  END IF;

  UPDATE public.stripe_payment_incidents
  SET details=COALESCE(details,'{}'::jsonb)||jsonb_build_object(
    'object_status',p_refund_status,
    'actual_amount',p_refund_amount,
    'actual_currency','jpy',
    'stripe_verified_at',now(),
    'stripe_verified_refund_id',p_refund_id,
    'stripe_verified_payment_intent_id',p_payment_intent_id
  )
  WHERE id=p_incident_id;
  RETURN jsonb_build_object('success',true,'verified',true);
END;
$function$;
ALTER FUNCTION public.record_stripe_refund_verification(uuid,text,bigint,text,text,text,bigint,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_stripe_refund_verification(uuid,text,bigint,text,text,text,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_stripe_refund_verification(uuid,text,bigint,text,text,text,bigint,text) TO service_role;

DO $patch_incident_reconciliation_identity$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean)');
  v_def text;
  v_old text := $old$AND COALESCE(v_incident.details ->> 'session_identity_mismatch','true') = 'false'))$old$;
  v_new text := $new$AND COALESCE(v_incident.details ->> 'session_identity_mismatch','true') = 'false'
         AND COALESCE(v_incident.details ->> 'purchase_generation_mismatch','true') = 'false'
         AND v_incident.details ->> 'actual_payment_intent_id' = (SELECT po.stripe_payment_intent_id FROM public.payment_orders po WHERE po.id=v_incident.payment_order_id)))$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'reconcile_stripe_payment_incident_financially is missing'; END IF;
  v_def:=pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'Refund fallback identity guard already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'Incident reconciliation identity clause differs from audited 012'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_incident_reconciliation_identity$;

DO $patch_paid_review_identity$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old text := $old$AND COALESCE(i.details ->> 'session_identity_mismatch','true') = 'false'))$old$;
  v_new text := $new$AND COALESCE(i.details ->> 'session_identity_mismatch','true') = 'false'
            AND COALESCE(i.details ->> 'purchase_generation_mismatch','true') = 'false'
            AND i.details ->> 'actual_payment_intent_id' = v_order.stripe_payment_intent_id))$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'release_stripe_paid_review_order is missing'; END IF;
  v_def:=pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'Paid-review Refund fallback identity guard already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'Paid-review identity clause differs from audited 012'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_paid_review_identity$;

COMMIT;
