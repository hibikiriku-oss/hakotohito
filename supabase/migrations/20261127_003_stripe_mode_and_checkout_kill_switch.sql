-- Stripe safety hardening for the coin-purchase flow.
-- Apply only after comparing the live database migration history and function definitions.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.payment_feature_settings') IS NULL
     OR to_regclass('public.payment_orders') IS NULL
     OR to_regclass('public.stripe_webhook_events') IS NULL
     OR to_regprocedure('public.acquire_global_mutation_gate_trigger()') IS NULL THEN
    RAISE EXCEPTION 'Required Hakotohito payment tables/global mutation gate are missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid='public.payment_feature_settings'::regclass
    AND tgname='trg_global_mutation_gate' AND NOT tgisinternal AND tgenabled <> 'D') THEN
    RAISE EXCEPTION 'payment_feature_settings global mutation gate trigger is missing';
  END IF;
END;
$preflight$;

ALTER TABLE public.payment_feature_settings
  ADD COLUMN IF NOT EXISTS coin_purchase_generation bigint NOT NULL DEFAULT 0;

ALTER TABLE public.payment_orders
  ADD COLUMN IF NOT EXISTS coin_purchase_generation bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS stripe_refund_amount_jpy bigint NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS stripe_refund_last_event_created bigint,
  ADD COLUMN IF NOT EXISTS stripe_dispute_id text,
  ADD COLUMN IF NOT EXISTS stripe_dispute_status text,
  ADD COLUMN IF NOT EXISTS stripe_disputed_amount_jpy integer,
  ADD COLUMN IF NOT EXISTS stripe_dispute_funds_state text,
  ADD COLUMN IF NOT EXISTS stripe_dispute_event_created bigint,
  ADD COLUMN IF NOT EXISTS stripe_dispute_event_id text;

DO $payment_financial_constraints$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.payment_orders'::regclass
    AND conname='payment_orders_stripe_refund_amount_nonnegative') THEN
    ALTER TABLE public.payment_orders ADD CONSTRAINT payment_orders_stripe_refund_amount_nonnegative
      CHECK (stripe_refund_amount_jpy >= 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.payment_orders'::regclass
    AND conname='payment_orders_stripe_dispute_amount_nonnegative') THEN
    ALTER TABLE public.payment_orders ADD CONSTRAINT payment_orders_stripe_dispute_amount_nonnegative
      CHECK (stripe_disputed_amount_jpy IS NULL OR stripe_disputed_amount_jpy >= 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.payment_orders'::regclass
    AND conname='payment_orders_stripe_dispute_funds_state_check') THEN
    ALTER TABLE public.payment_orders ADD CONSTRAINT payment_orders_stripe_dispute_funds_state_check
      CHECK (stripe_dispute_funds_state IS NULL OR stripe_dispute_funds_state IN ('funds_withdrawn','funds_reinstated'));
  END IF;
END;
$payment_financial_constraints$;

ALTER TABLE public.stripe_webhook_events
  ADD COLUMN IF NOT EXISTS livemode boolean,
  ADD COLUMN IF NOT EXISTS api_version text,
  ADD COLUMN IF NOT EXISTS payment_type text,
  ADD COLUMN IF NOT EXISTS payment_order_id text,
  ADD COLUMN IF NOT EXISTS ignored_reason_code text;

DO $webhook_constraints$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.stripe_webhook_events'::regclass
    AND conname='stripe_webhook_events_ignored_reason_length_check') THEN
    ALTER TABLE public.stripe_webhook_events ADD CONSTRAINT stripe_webhook_events_ignored_reason_length_check
      CHECK (ignored_reason_code IS NULL OR char_length(ignored_reason_code) <= 100);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.stripe_webhook_events'::regclass
    AND conname='stripe_webhook_events_api_version_length_check') THEN
    ALTER TABLE public.stripe_webhook_events ADD CONSTRAINT stripe_webhook_events_api_version_length_check
      CHECK (api_version IS NULL OR char_length(api_version) <= 100);
  END IF;
END;
$webhook_constraints$;

CREATE OR REPLACE FUNCTION public.set_coin_purchase_enabled(
  p_enabled boolean,
  p_admin_line_user_id text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_generation bigint;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_enabled IS NULL OR NULLIF(btrim(p_admin_line_user_id), '') IS NULL THEN
    RAISE EXCEPTION '決済設定の更新情報が不正です';
  END IF;
  UPDATE public.payment_feature_settings
  SET coin_purchase_enabled = p_enabled,
      coin_purchase_generation = coin_purchase_generation + CASE WHEN coin_purchase_enabled IS DISTINCT FROM p_enabled THEN 1 ELSE 0 END,
      updated_at = now(),
      updated_by_line_user_id = p_admin_line_user_id
  WHERE id = 1
  RETURNING coin_purchase_generation INTO v_generation;
  IF NOT FOUND THEN RAISE EXCEPTION '決済設定が見つかりません'; END IF;
  RETURN v_generation;
END;
$function$;
ALTER FUNCTION public.set_coin_purchase_enabled(boolean,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.set_coin_purchase_enabled(boolean,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_coin_purchase_enabled(boolean,text) TO service_role;

CREATE OR REPLACE FUNCTION public.coin_purchase_generation_is_active(p_generation bigint)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
  SELECT COALESCE((SELECT coin_purchase_enabled AND coin_purchase_generation = p_generation
    FROM public.payment_feature_settings WHERE id = 1), false);
$function$;
ALTER FUNCTION public.coin_purchase_generation_is_active(bigint) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.coin_purchase_generation_is_active(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.coin_purchase_generation_is_active(bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.attach_coin_purchase_checkout_session(
  p_order_id uuid,
  p_session_id text,
  p_session_url text,
  p_generation bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_order public.payment_orders%ROWTYPE;
  v_active boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_session_id), '') IS NULL
     OR p_session_url IS NULL OR p_session_url NOT LIKE 'https://checkout.stripe.com/%'
     OR p_generation IS NULL THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Checkout Session情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND OR v_order.status <> 'pending' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入注文がpendingではありません');
  END IF;
  IF v_order.coin_purchase_generation IS DISTINCT FROM p_generation THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入機能の世代が変わりました。古い注文のSession照合が必要です');
  END IF;
  IF v_order.stripe_checkout_session_id IS NOT NULL
     AND v_order.stripe_checkout_session_id IS DISTINCT FROM p_session_id THEN
    RETURN jsonb_build_object('success',false,'errorMessage','注文に別のCheckout Sessionが保存されています');
  END IF;
  UPDATE public.payment_orders
  SET stripe_checkout_session_id=p_session_id,
      stripe_checkout_url=p_session_url,
      updated_at=now()
  WHERE id=p_order_id AND status='pending';
  SELECT COALESCE((coin_purchase_enabled AND coin_purchase_generation=p_generation),false)
  INTO v_active FROM public.payment_feature_settings WHERE id=1;
  RETURN jsonb_build_object('success',true,'active',COALESCE(v_active,false));
END;
$function$;
ALTER FUNCTION public.attach_coin_purchase_checkout_session(uuid,text,text,bigint) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.attach_coin_purchase_checkout_session(uuid,text,text,bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.attach_coin_purchase_checkout_session(uuid,text,text,bigint) TO service_role;


CREATE OR REPLACE FUNCTION public.update_stripe_coin_order_dispute_state(
  p_order_id uuid,
  p_payment_intent_id text,
  p_dispute_id text,
  p_dispute_status text,
  p_disputed_amount integer,
  p_event_created bigint,
  p_event_id text,
  p_funds_state text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_order public.payment_orders%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_payment_intent_id),'') IS NULL
     OR NULLIF(btrim(p_dispute_id),'') IS NULL OR NULLIF(btrim(p_dispute_status),'') IS NULL
     OR p_disputed_amount IS NULL OR p_disputed_amount < 0
     OR p_event_created IS NULL OR p_event_created < 0
     OR NULLIF(btrim(p_event_id),'') IS NULL
     OR (p_funds_state IS NOT NULL AND p_funds_state NOT IN ('funds_withdrawn','funds_reinstated')) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Dispute状態の更新情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND OR v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id
     OR p_disputed_amount > v_order.amount_jpy THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Disputeの購入注文・金額・PaymentIntentが一致しません');
  END IF;
  IF v_order.stripe_dispute_event_created IS NOT NULL THEN
    IF v_order.stripe_dispute_event_created > p_event_created THEN
      RETURN jsonb_build_object('success',true,'staleEvent',true);
    END IF;
    IF v_order.stripe_dispute_event_created = p_event_created
       AND v_order.stripe_dispute_event_id IS DISTINCT FROM p_event_id THEN
      RETURN jsonb_build_object('success',false,'ambiguousOrdering',true,'errorMessage','同一秒に異なるDisputeイベントが存在します');
    END IF;
  END IF;
  UPDATE public.payment_orders SET
    stripe_dispute_id=p_dispute_id,
    stripe_dispute_status=p_dispute_status,
    stripe_disputed_amount_jpy=p_disputed_amount,
    stripe_dispute_funds_state=CASE WHEN stripe_dispute_id IS DISTINCT FROM p_dispute_id THEN p_funds_state ELSE COALESCE(p_funds_state,stripe_dispute_funds_state) END,
    stripe_dispute_event_created=p_event_created,
    stripe_dispute_event_id=p_event_id,
    updated_at=now()
  WHERE id=p_order_id;
  RETURN jsonb_build_object('success',true,'updated',true);
END;
$function$;
ALTER FUNCTION public.update_stripe_coin_order_dispute_state(uuid,text,text,text,integer,bigint,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.update_stripe_coin_order_dispute_state(uuid,text,text,text,integer,bigint,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.update_stripe_coin_order_dispute_state(uuid,text,text,text,integer,bigint,text,text) TO service_role;

COMMIT;
