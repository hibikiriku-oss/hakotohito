-- Hakotohito: configurable per-user monthly coin purchase cap.
-- Default: JPY 5,000 per calendar month in Asia/Tokyo.
-- Counts pending and successfully paid orders (including paid_review/refunded
-- states) by order creation month. Failed/cancelled orders do not consume cap.
-- ARTIFACT ONLY: inspect the target DB schema and migration history before applying.

BEGIN;

-- Follow the existing global mutation-gate lock order before any row locks/DML.
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.payment_feature_settings') IS NULL THEN
    RAISE EXCEPTION 'Required table public.payment_feature_settings is missing.';
  END IF;
  IF to_regclass('public.payment_orders') IS NULL THEN
    RAISE EXCEPTION 'Required table public.payment_orders is missing.';
  END IF;
  IF to_regclass('public.users') IS NULL OR to_regclass('public.coin_rate_settings') IS NULL THEN
    RAISE EXCEPTION 'Required user or coin-rate table is missing.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'coin_rate_settings'
      AND column_name = 'coin_purchase_yen_per_coin'
  ) THEN
    RAISE EXCEPTION 'coin_rate_settings.coin_purchase_yen_per_coin is missing.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.coin_rate_settings WHERE id = 1) THEN
    RAISE EXCEPTION 'coin_rate_settings row id=1 is missing.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'payment_orders'
      AND column_name = 'request_key'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'payment_orders'
      AND column_name = 'metadata'
  ) THEN
    RAISE EXCEPTION 'payment_orders is missing required request_key/metadata columns.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.payment_feature_settings WHERE id = 1) THEN
    RAISE EXCEPTION 'payment_feature_settings row id=1 is missing.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'payment_feature_settings'
      AND column_name = 'monthly_coin_purchase_limit_jpy'
  ) THEN
    RAISE EXCEPTION 'monthly_coin_purchase_limit_jpy already exists; inspect the current schema instead of reapplying.';
  END IF;
  IF to_regprocedure('public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,bigint,text,text,jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION 'create_coin_purchase_order_with_monthly_cap already exists; inspect its definition before proceeding.';
  END IF;
END;
$preflight$;

ALTER TABLE public.payment_feature_settings
  ADD COLUMN monthly_coin_purchase_limit_jpy integer NOT NULL DEFAULT 5000
  CONSTRAINT payment_feature_settings_monthly_coin_cap_check
  CHECK (monthly_coin_purchase_limit_jpy BETWEEN 1 AND 10000000);

CREATE FUNCTION public.create_coin_purchase_order_with_monthly_cap(
  p_user_id uuid,
  p_amount_jpy integer,
  p_coin_amount integer,
  p_coin_rate_yen integer,
  p_generation bigint,
  p_request_key text,
  p_description text,
  p_metadata jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog, public, pg_temp
AS $function$
DECLARE
  v_limit integer;
  v_purchase_enabled boolean;
  v_current_generation bigint;
  v_month_start timestamptz;
  v_next_month_start timestamptz;
  v_month_total bigint;
  v_user_status text;
  v_current_rate integer;
  v_existing public.payment_orders%ROWTYPE;
  v_order public.payment_orders%ROWTYPE;
BEGIN
  -- Match the lock order used by existing public mutation RPCs and triggers.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_user_id IS NULL
     OR p_amount_jpy IS NULL OR p_amount_jpy < 1 OR p_amount_jpy > 315000
     OR p_coin_amount IS NULL OR p_coin_amount < 1
     OR p_coin_rate_yen IS NULL OR p_coin_rate_yen < 1
     OR p_generation IS NULL OR p_generation < 0
     OR p_coin_amount::bigint * p_coin_rate_yen::bigint <> p_amount_jpy::bigint
     OR NULLIF(btrim(COALESCE(p_request_key, '')), '') IS NULL
     OR NULLIF(btrim(COALESCE(p_description, '')), '') IS NULL THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invalid_input');
  END IF;

  SELECT account_status INTO v_user_status
  FROM public.users
  WHERE id = p_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_user_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'inactive_user');
  END IF;

  SELECT coin_purchase_enabled, monthly_coin_purchase_limit_jpy, coin_purchase_generation
  INTO STRICT v_purchase_enabled, v_limit, v_current_generation
  FROM public.payment_feature_settings
  WHERE id = 1;
  IF v_purchase_enabled IS DISTINCT FROM true THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'purchase_disabled');
  END IF;
  IF v_current_generation IS DISTINCT FROM p_generation THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'generation_changed');
  END IF;

  -- Read the configured rate under the same transaction so a rate change
  -- between the API preflight and order creation cannot create a stale order.
  SELECT coin_purchase_yen_per_coin INTO v_current_rate
  FROM public.coin_rate_settings
  WHERE id = 1;
  IF v_current_rate IS NULL OR v_current_rate <> p_coin_rate_yen THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'rate_changed');
  END IF;

  -- Idempotent retry: return the exact order created by this request key.
  SELECT * INTO v_existing
  FROM public.payment_orders
  WHERE payer_user_id = p_user_id
    AND request_key = p_request_key
    AND payment_type = 'coin_purchase'
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.status <> 'pending' THEN
      RETURN jsonb_build_object('success', false, 'errorCode', 'request_key_conflict');
    END IF;
    RETURN jsonb_build_object('success', true, 'order', to_jsonb(v_existing), 'reused', true);
  END IF;

  -- Preserve the existing one-pending-order rule. Concurrent tabs converge on
  -- the already-created pending order instead of opening another Checkout.
  SELECT * INTO v_existing
  FROM public.payment_orders
  WHERE payer_user_id = p_user_id
    AND payment_type = 'coin_purchase'
    AND status = 'pending'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN jsonb_build_object('success', true, 'order', to_jsonb(v_existing), 'reused', true);
  END IF;

  -- Calendar-month boundaries are evaluated in Japan time.
  v_month_start := date_trunc('month', now() AT TIME ZONE 'Asia/Tokyo') AT TIME ZONE 'Asia/Tokyo';
  v_next_month_start := ((v_month_start AT TIME ZONE 'Asia/Tokyo') + interval '1 month') AT TIME ZONE 'Asia/Tokyo';

  SELECT COALESCE(SUM(amount_jpy), 0)::bigint
  INTO v_month_total
  FROM public.payment_orders
  WHERE payer_user_id = p_user_id
    AND payment_type = 'coin_purchase'
    AND status IN ('pending', 'paid', 'paid_review', 'partially_refunded', 'refunded')
    AND created_at >= v_month_start
    AND created_at < v_next_month_start;

  IF v_month_total + p_amount_jpy::bigint > v_limit::bigint THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'monthly_limit_exceeded',
      'monthlyLimitYen', v_limit,
      'monthlyPurchasedYen', v_month_total,
      'monthlyRemainingYen', GREATEST(0, v_limit::bigint - v_month_total)
    );
  END IF;

  INSERT INTO public.payment_orders (
    payment_type, payer_user_id, amount_jpy, currency,
    coin_amount, coin_rate_yen, coin_purchase_generation, status, request_key,
    description, metadata
  ) VALUES (
    'coin_purchase', p_user_id, p_amount_jpy, 'jpy',
    p_coin_amount, p_coin_rate_yen, p_generation, 'pending', p_request_key,
    btrim(p_description), COALESCE(p_metadata, '{}'::jsonb)
  )
  RETURNING * INTO v_order;

  RETURN jsonb_build_object('success', true, 'order', to_jsonb(v_order), 'reused', false);
END;
$function$;

ALTER FUNCTION public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,bigint,text,text,jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,bigint,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,bigint,text,text,jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
