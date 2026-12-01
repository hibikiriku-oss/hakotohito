-- Idempotent admin recovery for paid_review orders after external Stripe verification.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.payment_orders') IS NULL
     OR to_regclass('public.users') IS NULL
     OR to_regclass('public.coin_transactions') IS NULL
     OR to_regclass('public.stripe_payment_incidents') IS NULL
     OR to_regclass('public.stripe_account_financial_holds') IS NULL THEN
    RAISE EXCEPTION 'Stripe paid_review recovery prerequisites are missing';
  END IF;
END;
$preflight$;

CREATE TABLE IF NOT EXISTS public.stripe_paid_review_recovery_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_order_id uuid NOT NULL REFERENCES public.payment_orders(id) ON DELETE RESTRICT,
  admin_line_user_id text NOT NULL,
  note text NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 2000),
  result text NOT NULL CHECK (result IN ('credited','already_credited')),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.stripe_paid_review_recovery_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_paid_review_recovery_actions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON public.stripe_paid_review_recovery_actions TO service_role;

CREATE OR REPLACE FUNCTION public.release_stripe_paid_review_order(
  p_order_id uuid,
  p_admin_line_user_id text,
  p_note text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_order public.payment_orders%ROWTYPE;
  v_balance integer;
  v_new_balance bigint;
  v_account_status text;
  v_existing public.coin_transactions%ROWTYPE;
  v_key text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','再処理情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','購入注文が見つかりません'); END IF;
  IF v_order.status='paid' THEN
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');
    RETURN jsonb_build_object('success',true,'alreadyProcessed',true,'status','paid');
  END IF;
  IF v_order.status <> 'paid_review' OR v_order.stripe_checkout_session_id IS NULL
     OR v_order.stripe_payment_intent_id IS NULL THEN
    RETURN jsonb_build_object('success',false,'errorMessage','再処理対象のpaid_review注文ではありません');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.stripe_payment_incidents i
    WHERE i.payment_order_id=v_order.id
      AND (i.financial_status <> 'reconciled'
        OR i.incident_type LIKE 'refund:%'
        OR i.incident_type LIKE 'dispute:%'
        OR i.incident_type LIKE 'charge_refunded:%'
        OR i.incident_type LIKE 'refund_reconciliation:%'
        OR i.incident_type LIKE 'dispute_reconciliation:%'
        OR (i.incident_type LIKE 'checkout_reconciliation:%'
          AND COALESCE(i.details ->> 'session_identity_mismatch','false') = 'true'))
  ) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金・紛争または未照合の決済事故が残っているため自動付与できません');
  END IF;
  IF EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
    WHERE h.user_id=v_order.payer_user_id AND h.is_active=true) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入者アカウントに未解除の金融holdがあります');
  END IF;
  SELECT COALESCE(u.coin_balance,0),u.account_status
  INTO v_balance,v_account_status
  FROM public.users u WHERE u.id=v_order.payer_user_id FOR UPDATE;
  IF NOT FOUND OR v_account_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','購入者アカウントが有効ではありません');
  END IF;
  v_key := 'stripe_purchase:' || v_order.id::text;
  SELECT * INTO v_existing FROM public.coin_transactions WHERE idempotency_key=v_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.user_id IS DISTINCT FROM v_order.payer_user_id
       OR v_existing.amount IS DISTINCT FROM v_order.coin_amount
       OR v_existing.transaction_type IS DISTINCT FROM 'purchase_credit' THEN
      RETURN jsonb_build_object('success',false,'errorMessage','既存のコイン付与履歴が注文と一致しません');
    END IF;
    UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
    WHERE id=v_order.id;
    INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
    VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'already_credited');
    RETURN jsonb_build_object('success',true,'alreadyProcessed',true,'status','paid');
  END IF;
  v_new_balance := v_balance::bigint + v_order.coin_amount::bigint;
  IF v_new_balance > 2147483647 THEN
    RETURN jsonb_build_object('success',false,'reviewRequired',true,'errorMessage','コイン残高上限を超えるため付与できません');
  END IF;
  UPDATE public.users SET coin_balance=v_new_balance::integer WHERE id=v_order.payer_user_id;
  INSERT INTO public.coin_transactions(
    user_id,amount,transaction_type,description,balance_after,created_by_user_id,idempotency_key
  ) VALUES (
    v_order.payer_user_id,v_order.coin_amount,'purchase_credit',
    'Stripeコイン購入（管理者paid_review再処理）',v_new_balance::integer,
    v_order.payer_user_id,v_key
  );
  UPDATE public.payment_orders SET status='paid',updated_at=now(),paid_at=COALESCE(paid_at,now())
  WHERE id=v_order.id;
  INSERT INTO public.stripe_paid_review_recovery_actions(payment_order_id,admin_line_user_id,note,result)
  VALUES (v_order.id,p_admin_line_user_id,btrim(p_note),'credited');
  RETURN jsonb_build_object('success',true,'alreadyProcessed',false,'status','paid','coinAmount',v_order.coin_amount);
END;
$function$;
ALTER FUNCTION public.release_stripe_paid_review_order(uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.release_stripe_paid_review_order(uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.release_stripe_paid_review_order(uuid,text,text) TO service_role;

COMMIT;
