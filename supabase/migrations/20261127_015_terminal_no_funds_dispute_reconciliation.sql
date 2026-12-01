-- Allow a charge dispute that is terminally closed without any funds movement
-- to be reconciled without a fictitious clawback. Only warning_closed/prevented
-- plus an empty live balance_transactions array are accepted by the API.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

-- Extend the audit-state constraints for the new terminal no-funds outcome.
ALTER TABLE public.stripe_coin_order_reversals
  DROP CONSTRAINT IF EXISTS stripe_coin_order_reversals_last_action_check;
ALTER TABLE public.stripe_coin_order_reversals
  ADD CONSTRAINT stripe_coin_order_reversals_last_action_check
  CHECK (last_action IN ('refund','dispute_lost','dispute_won','dispute_no_funds'));

ALTER TABLE public.stripe_coin_financial_actions
  DROP CONSTRAINT IF EXISTS stripe_coin_financial_actions_action_check;
ALTER TABLE public.stripe_coin_financial_actions
  ADD CONSTRAINT stripe_coin_financial_actions_action_check
  CHECK (action IN ('refund_reversal','dispute_loss_reversal','dispute_won_verified','dispute_no_funds_verified','debt_settled'));

DO $patch_wallet_dispute_no_funds$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text)');
  v_def text;
  v_old_action text := $old$p_action NOT IN ('refund','dispute_lost','dispute_won')$old$;
  v_new_action text := $new$p_action NOT IN ('refund','dispute_lost','dispute_won','dispute_no_funds')$new$;
  v_old_dispute_id text := $old$(p_action IN ('dispute_lost','dispute_won') AND (NULLIF(btrim(p_dispute_id),'') IS NULL OR char_length(p_dispute_id)>255))$old$;
  v_new_dispute_id text := $new$(p_action IN ('dispute_lost','dispute_won','dispute_no_funds') AND (NULLIF(btrim(p_dispute_id),'') IS NULL OR char_length(p_dispute_id)>255))$new$;
  v_old_won text := $old$  ELSE
    IF p_dispute_status IS DISTINCT FROM 'won' OR p_funds_state IS DISTINCT FROM 'funds_reinstated'$old$;
  v_new_won text := $new$  ELSIF p_action='dispute_won' THEN
    IF p_dispute_status IS DISTINCT FROM 'won' OR p_funds_state IS DISTINCT FROM 'funds_reinstated'$new$;
  v_old_won_end text := $old$    v_target := CASE WHEN COALESCE(p_refunded_amount_jpy,0)>0
      THEN ceil((p_refunded_amount_jpy::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint
      ELSE 0 END;
  END IF;$old$;
  v_new_won_end text := $new$    v_target := CASE WHEN COALESCE(p_refunded_amount_jpy,0)>0
      THEN ceil((p_refunded_amount_jpy::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint
      ELSE 0 END;
  ELSE
    IF (p_dispute_status IS DISTINCT FROM 'warning_closed' AND p_dispute_status IS DISTINCT FROM 'prevented')
       OR p_funds_state IS NOT NULL
       OR p_disputed_amount_jpy IS DISTINCT FROM 0
       OR COALESCE(p_refunded_amount_jpy,0)<0
       OR COALESCE(p_refunded_amount_jpy,0)>v_order.amount_jpy THEN
      RETURN jsonb_build_object('success',false,'errorMessage','資金移動なしで終了したDisputeの状態・金額が不正です');
    END IF;
    IF EXISTS (SELECT 1 FROM public.stripe_coin_financial_actions a
      WHERE a.payment_order_id=p_order_id AND a.action='dispute_loss_reversal') THEN
      RETURN jsonb_build_object('success',false,'manualReviewRequired',true,
        'errorMessage','過去に敗訴によるコイン回収が存在します。自動減額せず個別照合してください');
    END IF;
    v_target := CASE WHEN COALESCE(p_refunded_amount_jpy,0)>0
      THEN ceil((p_refunded_amount_jpy::numeric * v_order.coin_amount::numeric) / v_order.amount_jpy::numeric)::bigint
      ELSE 0 END;
  END IF;$new$;
  v_old_incident_action text := $old$p_action IN ('dispute_lost','dispute_won')$old$;
  v_new_incident_action text := $new$p_action IN ('dispute_lost','dispute_won','dispute_no_funds')$new$;
  v_old_action_label text := $old$CASE p_action WHEN 'refund' THEN 'refund_reversal' WHEN 'dispute_lost' THEN 'dispute_loss_reversal' ELSE 'dispute_won_verified' END$old$;
  v_new_action_label text := $new$CASE p_action WHEN 'refund' THEN 'refund_reversal' WHEN 'dispute_lost' THEN 'dispute_loss_reversal' WHEN 'dispute_won' THEN 'dispute_won_verified' ELSE 'dispute_no_funds_verified' END$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'reconcile_stripe_coin_order_wallet is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new_action IN v_def)>0 AND position(v_new_won_end IN v_def)>0 THEN
    RAISE EXCEPTION 'dispute_no_funds wallet action already installed; inspect migration history';
  END IF;
  IF position(v_old_action IN v_def)=0 OR position(v_old_dispute_id IN v_def)=0
     OR position(v_old_won IN v_def)=0 OR position(v_old_won_end IN v_def)=0
     OR position(v_old_incident_action IN v_def)=0
     OR position(v_old_action_label IN v_def)=0 THEN
    RAISE EXCEPTION 'wallet reconciliation function differs from audited 009/010/013 contract';
  END IF;
  v_def := replace(v_def,v_old_action,v_new_action);
  v_def := replace(v_def,v_old_dispute_id,v_new_dispute_id);
  v_def := replace(v_def,v_old_won,v_new_won);
  v_def := replace(v_def,v_old_won_end,v_new_won_end);
  v_def := replace(v_def,v_old_incident_action,v_new_incident_action);
  v_def := replace(v_def,v_old_action_label,v_new_action_label);
  EXECUTE v_def;
END;
$patch_wallet_dispute_no_funds$;


DO $patch_paid_review_terminal_dispute_gate$
DECLARE
  v_oid oid := to_regprocedure('public.release_stripe_paid_review_order(uuid,text,text)');
  v_def text;
  v_old_direct text := $old$OR i.incident_type LIKE 'dispute:%'$old$;
  v_new_direct text := $new$OR (i.incident_type LIKE 'dispute:%' AND i.financial_status<>'reconciled')$new$;
  v_old_fallback text := $old$OR i.incident_type LIKE 'dispute_reconciliation:%'$old$;
  v_new_fallback text := $new$OR (i.incident_type LIKE 'dispute_reconciliation:%' AND i.financial_status<>'reconciled')$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'release_stripe_paid_review_order is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new_direct IN v_def)>0 AND position(v_new_fallback IN v_def)>0 THEN
    RAISE EXCEPTION 'paid_review terminal dispute gate already installed';
  END IF;
  IF position(v_old_direct IN v_def)=0 OR position(v_old_fallback IN v_def)=0 THEN
    RAISE EXCEPTION 'paid_review dispute gate differs from audited migration 012/014 contract';
  END IF;
  v_def := replace(v_def,v_old_direct,v_new_direct);
  v_def := replace(v_def,v_old_fallback,v_new_fallback);
  EXECUTE v_def;
END;
$patch_paid_review_terminal_dispute_gate$;

NOTIFY pgrst, 'reload schema';
COMMIT;
