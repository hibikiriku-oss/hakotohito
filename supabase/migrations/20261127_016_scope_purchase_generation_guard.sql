-- Purchase-generation changes are a kill switch for new Checkout fulfillment,
-- not a reason to strand valid refunds/disputes on historical paid orders.
-- For Refund/Dispute fallback incidents, require exact existing PaymentIntent
-- identity and compare any supplied generation metadata to the order, but do
-- not compare the historical order generation to the current global generation.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

CREATE OR REPLACE FUNCTION public.activate_stripe_webhook_reconciliation_hold(
  p_order_id uuid,
  p_payment_intent_id text,
  p_event_id text,
  p_event_created bigint,
  p_event_type text,
  p_incident_prefix text,
  p_actual_session_id text,
  p_details jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_order public.payment_orders%ROWTYPE;
  v_incident_type text;
  v_session_mismatch boolean;
  v_generation_mismatch boolean := false;
  v_current_generation bigint;
  v_details jsonb;
  v_supplied_generation text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_event_id),'') IS NULL
     OR p_event_created IS NULL OR p_event_created < 0
     OR NULLIF(btrim(p_event_type),'') IS NULL
     OR NULLIF(btrim(p_incident_prefix),'') IS NULL
     OR p_incident_prefix NOT IN ('refund_reconciliation','dispute_reconciliation','checkout_reconciliation')
     OR (p_details IS NOT NULL AND jsonb_typeof(p_details) <> 'object')
     OR (p_payment_intent_id IS NOT NULL AND char_length(p_payment_intent_id)>255)
     OR (p_actual_session_id IS NOT NULL AND char_length(p_actual_session_id)>255) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Webhook照合hold情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'notFound',true); END IF;

  IF p_incident_prefix IN ('refund_reconciliation','dispute_reconciliation') THEN
    -- Historical purchases remain reconcilable after the purchase kill switch
    -- increments the current generation. A Refund/Dispute must still identify
    -- the exact PaymentIntent already attached to this order.
    v_session_mismatch := p_payment_intent_id IS NULL
      OR v_order.stripe_payment_intent_id IS NULL
      OR v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id;
  ELSE
    -- Checkout fulfillment remains bound to the active purchase generation.
    v_session_mismatch := p_actual_session_id IS NULL OR p_payment_intent_id IS NULL
      OR (v_order.stripe_checkout_session_id IS NOT NULL
        AND v_order.stripe_checkout_session_id IS DISTINCT FROM p_actual_session_id)
      OR (v_order.stripe_payment_intent_id IS NOT NULL
        AND v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id);
  END IF;

  SELECT coin_purchase_generation INTO v_current_generation
  FROM public.payment_feature_settings WHERE id=1;
  IF p_incident_prefix='checkout_reconciliation' THEN
    v_generation_mismatch := v_order.coin_purchase_generation IS DISTINCT FROM v_current_generation;
  END IF;
  v_supplied_generation := COALESCE(p_details ->> 'coin_purchase_generation','');
  IF v_supplied_generation <> '' THEN
    IF v_supplied_generation !~ '^[0-9]+$' THEN
      v_generation_mismatch := true;
    ELSIF v_supplied_generation::numeric IS DISTINCT FROM v_order.coin_purchase_generation::numeric THEN
      v_generation_mismatch := true;
    END IF;
  END IF;

  v_incident_type := p_incident_prefix || ':' || p_event_id;
  v_details := COALESCE(p_details,'{}'::jsonb) || jsonb_build_object(
    'stripe_event_id',p_event_id,
    'stripe_event_created',p_event_created,
    'stripe_event_type',p_event_type,
    'actual_payment_intent_id',p_payment_intent_id,
    'order_payment_intent_id',v_order.stripe_payment_intent_id,
    'actual_checkout_session_id',p_actual_session_id,
    'order_checkout_session_id',v_order.stripe_checkout_session_id,
    'session_identity_mismatch',v_session_mismatch,
    'purchase_generation_mismatch',v_generation_mismatch,
    'reconciliation_required',true
  );
  INSERT INTO public.stripe_payment_incidents(
    payment_order_id,incident_type,stripe_payment_intent_id,amount_jpy,currency,details
  ) VALUES (
    v_order.id,v_incident_type,p_payment_intent_id,v_order.amount_jpy,'jpy',v_details
  ) ON CONFLICT (payment_order_id,incident_type) DO NOTHING;

  IF p_incident_prefix='checkout_reconciliation'
     AND p_actual_session_id IS NOT NULL
     AND (p_details ->> 'payment_status')='paid'
     AND v_order.status IN ('pending','cancelled','failed','paid_review') THEN
    UPDATE public.payment_orders SET
      status='paid_review',
      stripe_checkout_session_id=CASE WHEN NOT v_session_mismatch THEN COALESCE(stripe_checkout_session_id,p_actual_session_id) ELSE stripe_checkout_session_id END,
      stripe_payment_intent_id=CASE WHEN NOT v_session_mismatch THEN COALESCE(stripe_payment_intent_id,p_payment_intent_id) ELSE stripe_payment_intent_id END,
      paid_at=COALESCE(paid_at,now()), updated_at=now()
    WHERE id=v_order.id;
  END IF;
  RETURN jsonb_build_object('success',true,'incidentType',v_incident_type,
    'sessionIdentityMismatch',v_session_mismatch,
    'purchaseGenerationMismatch',v_generation_mismatch);
END;
$function$;
ALTER FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
