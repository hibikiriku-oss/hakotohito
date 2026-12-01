-- Financial policy for Stripe refunds / disputes:
-- * Successful cumulative refunds reverse ceil(refunded_yen * purchased_coins / paid_yen).
-- * A lost dispute with funds_withdrawn reverses the cumulative successful-refund amount plus the verified disputed amount.
-- * A won dispute is releasable only when Stripe reports funds_reinstated.
-- * Reverse available coins immediately; any shortfall becomes a coin-denominated debt.
-- * The account remains on financial hold until debt is settled and every incident
--   for the account is financially reconciled, and no paid-but-unfulfilled JPY remains. Admin UI status never releases a hold.
-- * A dispute that is later appealed after a lost-dispute clawback requires manual
--   compensating-credit review; it is not auto-credited by this migration.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000,20261116);

CREATE TABLE IF NOT EXISTS public.stripe_coin_order_reversals (
  payment_order_id uuid PRIMARY KEY REFERENCES public.payment_orders(id) ON DELETE RESTRICT,
  payer_user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  target_coin_amount integer NOT NULL DEFAULT 0 CHECK (target_coin_amount >= 0),
  reversed_coin_amount integer NOT NULL DEFAULT 0 CHECK (reversed_coin_amount >= 0),
  debt_remaining integer NOT NULL DEFAULT 0 CHECK (debt_remaining >= 0),
  unfulfilled_paid_amount_jpy bigint NOT NULL DEFAULT 0 CHECK (unfulfilled_paid_amount_jpy >= 0),
  last_action text NOT NULL CHECK (last_action IN ('refund','dispute_lost','dispute_won')),
  last_stripe_status text,
  last_funds_state text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (reversed_coin_amount + debt_remaining = target_coin_amount)
);
ALTER TABLE public.stripe_coin_order_reversals
  ADD COLUMN IF NOT EXISTS unfulfilled_paid_amount_jpy bigint NOT NULL DEFAULT 0 CHECK (unfulfilled_paid_amount_jpy >= 0);
ALTER TABLE public.stripe_coin_order_reversals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_coin_order_reversals FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.stripe_coin_order_reversals TO service_role;

CREATE TABLE IF NOT EXISTS public.stripe_coin_financial_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_order_id uuid NOT NULL REFERENCES public.payment_orders(id) ON DELETE RESTRICT,
  admin_line_user_id text NOT NULL,
  action text NOT NULL CHECK (action IN ('refund_reversal','dispute_loss_reversal','dispute_won_verified','debt_settled')),
  coin_amount integer NOT NULL CHECK (coin_amount >= 0),
  note text NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.stripe_coin_financial_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_coin_financial_actions FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON public.stripe_coin_financial_actions TO service_role;

CREATE OR REPLACE FUNCTION public.reconcile_stripe_coin_order_wallet(
  p_order_id uuid,
  p_admin_line_user_id text,
  p_action text,
  p_refunded_amount_jpy bigint,
  p_disputed_amount_jpy bigint,
  p_dispute_id text,
  p_refund_ids text[],
  p_charge_ids text[],
  p_dispute_status text,
  p_funds_state text,
  p_confirmed_in_stripe boolean,
  p_note text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_order public.payment_orders%ROWTYPE;
  v_wallet public.stripe_coin_order_reversals%ROWTYPE;
  v_balance integer;
  v_target bigint;
  v_increment bigint;
  v_debit bigint;
  v_debt bigint;
  v_new_balance bigint;
  v_key text;
  v_purchase_credited boolean := false;
  v_unfulfilled_remaining_jpy bigint := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000,20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL
     OR p_action NOT IN ('refund','dispute_lost','dispute_won')
     OR p_confirmed_in_stripe IS DISTINCT FROM true
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000
     OR (p_action IN ('dispute_lost','dispute_won') AND (NULLIF(btrim(p_dispute_id),'') IS NULL OR char_length(p_dispute_id)>255))
     OR COALESCE(array_length(p_refund_ids,1),0)>10000 OR COALESCE(array_length(p_charge_ids,1),0)>10000 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Stripe照合情報が不正です');
  END IF;
  SELECT * INTO v_order FROM public.payment_orders
  WHERE id=p_order_id AND payment_type='coin_purchase' FOR UPDATE;
  IF NOT FOUND OR v_order.amount_jpy<=0 OR v_order.coin_amount<=0 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','コイン購入注文が見つからないか金額が不正です');
  END IF;
  SELECT EXISTS (SELECT 1 FROM public.coin_transactions ct
    WHERE ct.user_id=v_order.payer_user_id AND ct.transaction_type='purchase_credit'
      AND ct.amount>0 AND ct.idempotency_key='stripe_purchase:'||p_order_id::text)
    INTO v_purchase_credited;
  IF p_action='refund' THEN
    IF p_refunded_amount_jpy IS NULL OR p_refunded_amount_jpy<0 OR p_refunded_amount_jpy>v_order.amount_jpy
       OR COALESCE(array_length(p_refund_ids,1),0)=0 THEN
      RETURN jsonb_build_object('success',false,'errorMessage','Stripeで確認したRefund一覧または累計返金額が不正です');
    END IF;
    v_target := CASE WHEN p_refunded_amount_jpy>0
      THEN ceil((p_refunded_amount_jpy::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint
      ELSE 0 END;
  ELSIF p_action='dispute_lost' THEN
    IF p_dispute_status IS DISTINCT FROM 'lost' OR p_funds_state IS DISTINCT FROM 'funds_withdrawn'
       OR p_disputed_amount_jpy IS NULL OR p_disputed_amount_jpy<=0
       OR p_disputed_amount_jpy>v_order.amount_jpy
       OR COALESCE(p_refunded_amount_jpy,0)<0
       OR COALESCE(p_refunded_amount_jpy,0)+p_disputed_amount_jpy>v_order.amount_jpy THEN
      RETURN jsonb_build_object('success',false,'errorMessage','紛争敗訴・資金引落し・返金累計・Dispute金額が整合しません');
    END IF;
    v_target := ceil(((COALESCE(p_refunded_amount_jpy,0)+p_disputed_amount_jpy)::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint;
  ELSE
    IF p_dispute_status IS DISTINCT FROM 'won' OR p_funds_state IS DISTINCT FROM 'funds_reinstated'
       OR p_disputed_amount_jpy IS NULL OR p_disputed_amount_jpy<=0
       OR p_disputed_amount_jpy>v_order.amount_jpy
       OR COALESCE(p_refunded_amount_jpy,0)<0 OR COALESCE(p_refunded_amount_jpy,0)>v_order.amount_jpy THEN
      RETURN jsonb_build_object('success',false,'errorMessage','紛争勝訴・資金再入金・Dispute金額・返金累計を確認できません');
    END IF;
    IF EXISTS (SELECT 1 FROM public.stripe_coin_financial_actions a
      WHERE a.payment_order_id=p_order_id AND a.action='dispute_loss_reversal') THEN
      RETURN jsonb_build_object('success',false,'manualReviewRequired',true,
        'errorMessage','敗訴確定後の勝訴・資金再入金です。自動補償せず、補償クレジットの個別審査が必要です');
    END IF;
    v_target := CASE WHEN COALESCE(p_refunded_amount_jpy,0)>0
      THEN ceil((p_refunded_amount_jpy::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint
      ELSE 0 END;
  END IF;
  -- paid_review / failed fulfillment orders have not received purchase coins.
  -- Do not create clawback debt, but retain an order-level hold for any paid
  -- amount that remains neither refunded nor withdrawn by a lost dispute.
  IF NOT v_purchase_credited THEN
    IF p_action='dispute_lost' THEN
      v_unfulfilled_remaining_jpy := v_order.amount_jpy
        - COALESCE(p_refunded_amount_jpy,0) - COALESCE(p_disputed_amount_jpy,0);
    ELSE
      v_unfulfilled_remaining_jpy := v_order.amount_jpy - COALESCE(p_refunded_amount_jpy,0);
    END IF;
    IF v_unfulfilled_remaining_jpy<0 THEN
      RETURN jsonb_build_object('success',false,'errorMessage','未付与注文の未精算金額が不正です');
    END IF;
    v_target := 0;
  END IF;
  IF v_target<0 OR v_target>v_order.coin_amount THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返還対象コイン数が注文上限を超えています');
  END IF;
  INSERT INTO public.stripe_coin_order_reversals(payment_order_id,payer_user_id,target_coin_amount,
    reversed_coin_amount,debt_remaining,last_action,last_stripe_status,last_funds_state)
  VALUES (p_order_id,v_order.payer_user_id,0,0,0,p_action,p_dispute_status,p_funds_state)
  ON CONFLICT (payment_order_id) DO NOTHING;
  SELECT * INTO v_wallet FROM public.stripe_coin_order_reversals
  WHERE payment_order_id=p_order_id FOR UPDATE;
  IF v_target<v_wallet.target_coin_amount THEN
    RETURN jsonb_build_object('success',false,'manualReviewRequired',true,
      'errorMessage','Stripeの状態が過去の確定済み返還額を下回っています。自動減額せず個別照合してください');
  END IF;
  v_increment := v_target-v_wallet.target_coin_amount;
  SELECT COALESCE(coin_balance,0) INTO v_balance FROM public.users
  WHERE id=v_order.payer_user_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','購入者が見つかりません'); END IF;
  v_debit := LEAST(v_increment,GREATEST(v_balance,0)::bigint);
  v_debt := v_increment-v_debit;
  IF v_debit>0 THEN
    PERFORM set_config('hakotohito.allow_stripe_clawback','on',true);
    UPDATE public.users SET coin_balance=(v_balance::bigint-v_debit)::integer WHERE id=v_order.payer_user_id;
    PERFORM set_config('hakotohito.allow_stripe_clawback','off',true);
    v_key := 'stripe_clawback:'||p_order_id::text||':'||v_target::text;
    INSERT INTO public.coin_transactions(user_id,amount,transaction_type,description,balance_after,
      created_by_user_id,idempotency_key)
    VALUES (v_order.payer_user_id,-v_debit::integer,'admin_adjustment',
      'Stripe返金・チャージバックに伴うコイン回収', (v_balance::bigint-v_debit)::integer,
      v_order.payer_user_id,v_key)
    ON CONFLICT (idempotency_key) DO NOTHING;
  END IF;
  UPDATE public.stripe_coin_order_reversals SET
    target_coin_amount=v_target::integer,
    reversed_coin_amount=(reversed_coin_amount+v_debit)::integer,
    debt_remaining=(debt_remaining+v_debt)::integer,
    unfulfilled_paid_amount_jpy=v_unfulfilled_remaining_jpy,
    last_action=p_action,last_stripe_status=p_dispute_status,last_funds_state=p_funds_state,updated_at=now()
  WHERE payment_order_id=p_order_id;
  INSERT INTO public.stripe_coin_financial_actions(payment_order_id,admin_line_user_id,action,
    coin_amount,note) VALUES (p_order_id,p_admin_line_user_id,
    CASE p_action WHEN 'refund' THEN 'refund_reversal' WHEN 'dispute_lost' THEN 'dispute_loss_reversal' ELSE 'dispute_won_verified' END,
    v_increment::integer,btrim(p_note));
  IF (SELECT debt_remaining FROM public.stripe_coin_order_reversals WHERE payment_order_id=p_order_id)=0
     AND v_unfulfilled_remaining_jpy=0 THEN
    UPDATE public.stripe_payment_incidents SET financial_status='reconciled',
      financial_reconciled_at=now(),financial_reconciled_by_line_user_id=p_admin_line_user_id,
      financial_reconciliation_note=btrim(p_note)
    WHERE payment_order_id=p_order_id
      AND (
        (incident_type LIKE 'refund:%' AND split_part(incident_type,':',2)=ANY(COALESCE(p_refund_ids,ARRAY[]::text[])))
        OR (incident_type LIKE 'charge_refunded:%' AND split_part(incident_type,':',2)=ANY(COALESCE(p_charge_ids,ARRAY[]::text[])))
        OR (incident_type LIKE 'refund_reconciliation:%'
          AND details->>'actual_payment_intent_id'=v_order.stripe_payment_intent_id
          AND COALESCE((details->>'session_identity_mismatch')::boolean,false)=false
          AND COALESCE((details->>'purchase_generation_mismatch')::boolean,false)=false
          AND details->>'stripe_object_id'=ANY(COALESCE(p_refund_ids,ARRAY[]::text[])))
        OR (p_action IN ('dispute_lost','dispute_won') AND (
          incident_type='dispute:'||p_dispute_id
          OR (incident_type LIKE 'dispute_reconciliation:%'
            AND details->>'actual_payment_intent_id'=v_order.stripe_payment_intent_id
            AND COALESCE((details->>'session_identity_mismatch')::boolean,false)=false
            AND COALESCE((details->>'purchase_generation_mismatch')::boolean,false)=false
            AND details->>'stripe_object_id'=p_dispute_id)
        ))
      );
  END IF;
  UPDATE public.stripe_account_financial_holds h SET
    is_active=(EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
      WHERE r.payer_user_id=v_order.payer_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
      OR EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')),
    reason='stripe_refund_dispute_wallet_reconciliation',updated_at=now(),
    released_at=CASE WHEN NOT EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
      WHERE r.payer_user_id=v_order.payer_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
      AND NOT EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')
      THEN now() ELSE h.released_at END,
    released_by_line_user_id=CASE WHEN NOT EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
      WHERE r.payer_user_id=v_order.payer_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
      AND NOT EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')
      THEN p_admin_line_user_id ELSE h.released_by_line_user_id END
  WHERE h.user_id=v_order.payer_user_id;
  RETURN jsonb_build_object('success',true,'targetCoinAmount',v_target,
    'reversedCoinAmount',v_wallet.reversed_coin_amount+v_debit,
    'debtRemaining',v_wallet.debt_remaining+v_debt,
    'unfulfilledPaidAmountJpy',v_unfulfilled_remaining_jpy,
    'holdRemains',(v_debt>0 OR v_unfulfilled_remaining_jpy>0 OR EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r WHERE r.payer_user_id=v_order.payer_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0)) OR EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
      JOIN public.payment_orders po ON po.id=i.payment_order_id
      WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')));
END;
$function$;
ALTER FUNCTION public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text) TO service_role;

CREATE OR REPLACE FUNCTION public.settle_stripe_coin_order_debt(
  p_order_id uuid,p_admin_line_user_id text,p_paid_coin_amount integer,p_note text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE v_wallet public.stripe_coin_order_reversals%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000,20261116);
  IF p_order_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL
     OR p_paid_coin_amount IS NULL OR p_paid_coin_amount<=0
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','債務精算情報が不正です');
  END IF;
  SELECT * INTO v_wallet FROM public.stripe_coin_order_reversals
  WHERE payment_order_id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','返還債務が見つかりません'); END IF;
  IF p_paid_coin_amount>v_wallet.debt_remaining THEN
    RETURN jsonb_build_object('success',false,'errorMessage','精算額が未払い債務を超えています');
  END IF;
  UPDATE public.stripe_coin_order_reversals SET
    debt_remaining=debt_remaining-p_paid_coin_amount,
    reversed_coin_amount=reversed_coin_amount+p_paid_coin_amount,
    updated_at=now() WHERE payment_order_id=p_order_id;
  INSERT INTO public.stripe_coin_financial_actions(payment_order_id,admin_line_user_id,action,coin_amount,note)
  VALUES (p_order_id,p_admin_line_user_id,'debt_settled',p_paid_coin_amount,btrim(p_note));
  -- This accounting write never clears financial incidents or releases a hold.
  -- A fresh Stripe API reconciliation is required after external settlement.
  RETURN jsonb_build_object('success',true,'debtRemaining',
    (SELECT debt_remaining FROM public.stripe_coin_order_reversals WHERE payment_order_id=p_order_id));
END;
$function$;
ALTER FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text) TO service_role;

-- The account-level debit trigger permits only this narrowly scoped, service-role
-- reconciliation debit in addition to the mandatory completion-fee exception.
CREATE OR REPLACE FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
BEGIN
  IF NEW.coin_balance < OLD.coin_balance
     AND COALESCE(current_setting('hakotohito.allow_mandatory_completion_fee',true),'')<>'on'
     AND COALESCE(current_setting('hakotohito.allow_stripe_clawback',true),'')<>'on'
     AND EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
       WHERE h.user_id=NEW.id AND h.is_active=true) THEN
    RAISE EXCEPTION 'STRIPE_FINANCIAL_HOLD: コイン決済の確認中のため、通常のコイン消費を停止しています。' USING ERRCODE='P0001';
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold() FROM PUBLIC,anon,authenticated;

COMMIT;
