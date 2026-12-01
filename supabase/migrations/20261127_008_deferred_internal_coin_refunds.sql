-- Finalized policy: an internal coin refund must never block a valid cancellation
-- solely because the recipient's integer wallet is at its ceiling. Record a
-- durable liability and settle it exactly once when the full amount fits.
-- This is NOT a Stripe cash refund; it applies to refund_coin_transaction only.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

CREATE TABLE IF NOT EXISTS public.coin_refund_liabilities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source_transaction_id uuid NOT NULL UNIQUE REFERENCES public.coin_transactions(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  amount integer NOT NULL CHECK (amount > 0),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 250),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','settled')),
  refund_transaction_id uuid UNIQUE REFERENCES public.coin_transactions(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  settled_at timestamptz,
  settled_by text,
  CHECK ((status='pending' AND refund_transaction_id IS NULL AND settled_at IS NULL)
      OR (status='settled' AND refund_transaction_id IS NOT NULL AND settled_at IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS idx_coin_refund_liabilities_pending_user
  ON public.coin_refund_liabilities(user_id, created_at) WHERE status='pending';
ALTER TABLE public.coin_refund_liabilities ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.coin_refund_liabilities FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.coin_refund_liabilities TO service_role;

-- Replace the fail-closed exception introduced by migration 004 with a
-- transactionally recorded pending liability. All other validations and the
-- exact idempotency/legacy-linking behavior from 004 remain unchanged.
DO $defer_overflow$
DECLARE
  v_oid oid := to_regprocedure('public.refund_coin_transaction(uuid,text)');
  v_def text;
  v_old text := E'  IF v_amount::bigint > 2147483647 OR v_new_balance > 2147483647 THEN\n    RAISE EXCEPTION ''COIN_REFUND_BALANCE_OVERFLOW: 返金残高が上限を超えるため、返金・キャンセルを保留しました。管理者確認が必要です。'' USING ERRCODE = ''22003'';\n  END IF;';
  v_new text := E'  IF v_amount::bigint > 2147483647 OR v_new_balance > 2147483647 THEN\n    INSERT INTO public.coin_refund_liabilities(source_transaction_id,user_id,amount,reason)\n    VALUES (v_source.id,v_source.user_id,v_amount::integer,left(p_reason,250))\n    ON CONFLICT (source_transaction_id) DO NOTHING;\n    RETURN jsonb_build_object(''success'',true,''alreadyRefunded'',false,''refundPending'',true,\n      ''refundAmount'',v_amount,''balanceAfter'',v_balance,''refundLiabilityPending'',true);\n  END IF;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'refund_coin_transaction(uuid,text) is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN
    RAISE EXCEPTION 'Deferred refund liability behavior already exists; inspect migration history';
  END IF;
  IF position(v_old IN v_def)=0 THEN
    RAISE EXCEPTION 'refund_coin_transaction does not match migration 004 overflow-guard contract; manual reconciliation required';
  END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$defer_overflow$;

-- If a later retry of refund_coin_transaction itself finds enough wallet room,
-- synchronize the previously deferred liability in the same transaction.
DO $sync_direct_settlement$
DECLARE
  v_oid oid := to_regprocedure('public.refund_coin_transaction(uuid,text)');
  v_def text;
  v_marker text := E'  ) RETURNING * INTO v_existing;\n\n  RETURN jsonb_build_object(''success'',true,''alreadyRefunded'',false,';
  v_replacement text := E'  ) RETURNING * INTO v_existing;\n\n  UPDATE public.coin_refund_liabilities SET status=''settled'',refund_transaction_id=v_existing.id,
    settled_at=now(),settled_by=''refund_coin_transaction''
  WHERE source_transaction_id=v_source.id AND status=''pending'';\n\n  RETURN jsonb_build_object(''success'',true,''alreadyRefunded'',false,';
BEGIN
  v_def := pg_get_functiondef(v_oid);
  IF position(v_replacement IN v_def)=0 THEN
    IF position(v_marker IN v_def)=0 THEN
      RAISE EXCEPTION 'Could not locate refund_coin_transaction successful-credit return block';
    END IF;
    EXECUTE replace(v_def,v_marker,v_replacement);
  END IF;
END;
$sync_direct_settlement$;

CREATE TABLE IF NOT EXISTS public.coin_refund_liability_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  liability_id uuid NOT NULL REFERENCES public.coin_refund_liabilities(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('settled','already_settled')),
  actor text NOT NULL,
  note text NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.coin_refund_liability_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.coin_refund_liability_actions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON public.coin_refund_liability_actions TO service_role;

CREATE OR REPLACE FUNCTION public.settle_coin_refund_liability(
  p_liability_id uuid,
  p_actor text,
  p_note text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_liability public.coin_refund_liabilities%ROWTYPE;
  v_balance integer;
  v_new_balance bigint;
  v_refund public.coin_transactions%ROWTYPE;
  v_source public.coin_transactions%ROWTYPE;
  v_key text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000,20261116);
  IF p_liability_id IS NULL OR NULLIF(btrim(p_actor),'') IS NULL
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金債務の精算情報が不正です');
  END IF;
  SELECT * INTO v_liability FROM public.coin_refund_liabilities
  WHERE id=p_liability_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','返金債務が見つかりません'); END IF;
  IF v_liability.status='settled' THEN
    INSERT INTO public.coin_refund_liability_actions(liability_id,action,actor,note)
    VALUES (v_liability.id,'already_settled',p_actor,btrim(p_note));
    RETURN jsonb_build_object('success',true,'alreadySettled',true,'refundTransactionId',v_liability.refund_transaction_id);
  END IF;
  SELECT * INTO v_source FROM public.coin_transactions WHERE id=v_liability.source_transaction_id FOR UPDATE;
  IF NOT FOUND OR v_source.user_id IS DISTINCT FROM v_liability.user_id
     OR v_source.amount >= 0 THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金元取引と債務記録が一致しません');
  END IF;
  SELECT COALESCE(coin_balance,0) INTO v_balance FROM public.users
  WHERE id=v_liability.user_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','返金先ユーザーが見つかりません'); END IF;
  v_new_balance := v_balance::bigint + v_liability.amount::bigint;
  v_key := 'refund_source:' || v_source.id::text;
  SELECT * INTO v_refund FROM public.coin_transactions
  WHERE source_transaction_id=v_source.id OR idempotency_key=v_key FOR UPDATE;
  IF NOT FOUND AND v_new_balance > 2147483647 THEN
    RETURN jsonb_build_object('success',false,'pending',true,'errorCode','COIN_REFUND_BALANCE_OVERFLOW',
      'errorMessage','残高上限のため未精算です。残高に十分な空きができてから再実行してください');
  END IF;
  IF FOUND THEN
    IF v_refund.user_id IS DISTINCT FROM v_liability.user_id
       OR v_refund.amount IS DISTINCT FROM v_liability.amount
       OR v_refund.transaction_type IS DISTINCT FROM 'admin_adjustment' THEN
      RETURN jsonb_build_object('success',false,'errorMessage','既存返金履歴が返金債務と一致しません');
    END IF;
  ELSE
    UPDATE public.users SET coin_balance=v_new_balance::integer WHERE id=v_liability.user_id;
    INSERT INTO public.coin_transactions(
      user_id,amount,transaction_type,description,balance_after,
      request_id,application_id,match_id,band_id,lesson_application_id,
      created_by_user_id,idempotency_key,source_transaction_id
    ) VALUES (
      v_liability.user_id,v_liability.amount,'admin_adjustment',
      left(v_liability.reason,250) || '（上限超過返金の繰延精算）',v_new_balance::integer,
      v_source.request_id,v_source.application_id,v_source.match_id,v_source.band_id,
      v_source.lesson_application_id,v_liability.user_id,v_key,v_source.id
    ) RETURNING * INTO v_refund;
  END IF;
  UPDATE public.coin_refund_liabilities SET status='settled',refund_transaction_id=v_refund.id,
    settled_at=now(),settled_by=p_actor WHERE id=v_liability.id;
  INSERT INTO public.coin_refund_liability_actions(liability_id,action,actor,note)
  VALUES (v_liability.id,'settled',p_actor,btrim(p_note));
  RETURN jsonb_build_object('success',true,'alreadySettled',false,'refundTransactionId',v_refund.id,
    'refundAmount',v_liability.amount,'balanceAfter',COALESCE((SELECT coin_balance FROM public.users WHERE id=v_liability.user_id),v_balance));
END;
$function$;
ALTER FUNCTION public.settle_coin_refund_liability(uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.settle_coin_refund_liability(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.settle_coin_refund_liability(uuid,text,text) TO service_role;

COMMIT;
