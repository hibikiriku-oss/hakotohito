-- An external settlement reference identifies one real-world payment globally,
-- not merely within one order. Reusing the same bank/payment reference against
-- a second order must not settle a second debt.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight_external_settlement_references$
DECLARE
  v_duplicate_count bigint;
BEGIN
  SELECT COUNT(*) INTO v_duplicate_count
  FROM (
    SELECT idempotency_key
    FROM public.stripe_coin_financial_actions
    WHERE action='debt_settled' AND idempotency_key IS NOT NULL
    GROUP BY idempotency_key
    HAVING COUNT(*)>1
  ) duplicates;
  IF v_duplicate_count>0 THEN
    RAISE EXCEPTION 'Cannot enforce global external settlement references: % duplicate keys already exist; manual review required',v_duplicate_count;
  END IF;
END;
$preflight_external_settlement_references$;

CREATE UNIQUE INDEX IF NOT EXISTS stripe_coin_financial_actions_debt_reference_global_uidx
  ON public.stripe_coin_financial_actions(idempotency_key)
  WHERE action='debt_settled' AND idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.settle_stripe_coin_order_debt(
  p_order_id uuid,
  p_admin_line_user_id text,
  p_paid_coin_amount integer,
  p_note text,
  p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_wallet public.stripe_coin_order_reversals%ROWTYPE;
  v_action public.stripe_coin_financial_actions%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000,20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL
     OR p_paid_coin_amount IS NULL OR p_paid_coin_amount<=0
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000
     OR NULLIF(btrim(p_idempotency_key),'') IS NULL OR char_length(p_idempotency_key)>128 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','債務精算情報が不正です');
  END IF;
  SELECT * INTO v_wallet FROM public.stripe_coin_order_reversals
  WHERE payment_order_id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','返還債務が見つかりません'); END IF;

  -- Check the external reference globally. Reusing it on another order is a
  -- conflict, not a fresh settlement. The global unique index is the final
  -- race guard; the common mutation lock serializes this function's writers.
  SELECT * INTO v_action FROM public.stripe_coin_financial_actions
  WHERE idempotency_key=p_idempotency_key AND action='debt_settled' FOR UPDATE;
  IF FOUND THEN
    IF v_action.payment_order_id IS DISTINCT FROM p_order_id
       OR v_action.coin_amount<>p_paid_coin_amount THEN
      RETURN jsonb_build_object('success',false,
        'errorMessage','この外部精算参照番号は別注文または異なる精算額ですでに使用されています');
    END IF;
    RETURN jsonb_build_object('success',true,'alreadyProcessed',true,
      'debtRemaining',v_wallet.debt_remaining,'holdRemains',true,
      'message','精算記録は既に登録済みです。Stripe最新状態の再照合後にhold解除を判定してください');
  END IF;
  IF p_paid_coin_amount>v_wallet.debt_remaining THEN
    RETURN jsonb_build_object('success',false,'errorMessage','精算額が未払い債務を超えています');
  END IF;
  UPDATE public.stripe_coin_order_reversals SET
    debt_remaining=debt_remaining-p_paid_coin_amount,
    reversed_coin_amount=reversed_coin_amount+p_paid_coin_amount,
    updated_at=now()
  WHERE payment_order_id=p_order_id
  RETURNING * INTO v_wallet;
  INSERT INTO public.stripe_coin_financial_actions(
    payment_order_id,admin_line_user_id,action,coin_amount,note,idempotency_key
  ) VALUES (p_order_id,p_admin_line_user_id,'debt_settled',p_paid_coin_amount,btrim(p_note),p_idempotency_key);
  RETURN jsonb_build_object('success',true,'alreadyProcessed',false,
    'debtRemaining',v_wallet.debt_remaining,'holdRemains',true,
    'message','債務精算を記録しました。Stripe最新状態を再照合するまで金融holdは解除されません');
END;
$function$;
ALTER FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text,text) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
