-- Preserve independent/manual account holds when Stripe incident reconciliation
-- refreshes the Stripe-owned financial hold. A Stripe reconciliation must never
-- release or relabel an unrelated active hold on the same user.
-- Apply after migrations 004 through 012.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

CREATE OR REPLACE FUNCTION public.refresh_stripe_account_financial_hold_for_incident()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog','public','pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_blocked boolean;
BEGIN
  SELECT po.payer_user_id INTO v_user_id
  FROM public.payment_orders po
  WHERE po.id=NEW.payment_order_id;
  IF v_user_id IS NULL THEN RETURN NEW; END IF;

  IF NEW.financial_status <> 'reconciled' THEN
    INSERT INTO public.stripe_account_financial_holds AS existing(
      user_id,is_active,reason,updated_at,released_at,released_by_line_user_id
    ) VALUES (v_user_id,true,'stripe_payment_incident',now(),NULL,NULL)
    ON CONFLICT (user_id) DO UPDATE SET
      is_active=true,
      reason=CASE
        WHEN existing.is_active AND existing.reason NOT IN (
          'stripe_payment_incident','legacy_stripe_payment_incident',
          'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
        ) THEN existing.reason
        ELSE 'stripe_payment_incident'
      END,
      updated_at=now(),released_at=NULL,released_by_line_user_id=NULL;
  ELSE
    SELECT
      EXISTS (
        SELECT 1 FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_user_id AND i.financial_status<>'reconciled'
      )
      OR EXISTS (
        SELECT 1 FROM public.stripe_coin_order_reversals r
        WHERE r.payer_user_id=v_user_id
          AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0)
      )
      OR EXISTS (
        SELECT 1 FROM public.stripe_account_financial_holds h
        WHERE h.user_id=v_user_id AND h.is_active=true
          AND h.reason NOT IN (
            'stripe_payment_incident','legacy_stripe_payment_incident',
            'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
          )
      )
    INTO v_blocked;

    INSERT INTO public.stripe_account_financial_holds AS existing(
      user_id,is_active,reason,updated_at,released_at,released_by_line_user_id
    ) VALUES (
      v_user_id,v_blocked,'stripe_payment_incident',now(),
      CASE WHEN v_blocked THEN NULL ELSE now() END,
      CASE WHEN v_blocked THEN NULL ELSE NEW.financial_reconciled_by_line_user_id END
    )
    ON CONFLICT (user_id) DO UPDATE SET
      is_active=EXCLUDED.is_active,
      reason=CASE
        WHEN existing.is_active AND existing.reason NOT IN (
          'stripe_payment_incident','legacy_stripe_payment_incident',
          'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
        ) THEN existing.reason
        ELSE EXCLUDED.reason
      END,
      updated_at=now(),
      released_at=CASE WHEN EXCLUDED.is_active THEN NULL ELSE now() END,
      released_by_line_user_id=CASE
        WHEN EXCLUDED.is_active THEN NULL
        ELSE NEW.financial_reconciled_by_line_user_id
      END;
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.refresh_stripe_account_financial_hold_for_incident() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.refresh_stripe_account_financial_hold_for_incident() FROM PUBLIC,anon,authenticated;

-- The wallet reconciliation RPC also updates the account hold directly, so it
-- must apply the same preservation rule rather than bypassing the trigger.
DO $patch_wallet_reconciliation_hold_refresh$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text)');
  v_def text;
  v_old text := $old$  UPDATE public.stripe_account_financial_holds h SET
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
  WHERE h.user_id=v_order.payer_user_id;$old$;
  v_new text := $new$  INSERT INTO public.stripe_account_financial_holds AS existing(
    user_id,is_active,reason,updated_at,released_at,released_by_line_user_id
  )
  SELECT v_order.payer_user_id,
    (EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
      WHERE r.payer_user_id=v_order.payer_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
     OR EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
       JOIN public.payment_orders po ON po.id=i.payment_order_id
       WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')),
    'stripe_refund_dispute_wallet_reconciliation',now(),NULL,NULL
  ON CONFLICT (user_id) DO UPDATE SET
    is_active=EXCLUDED.is_active OR (existing.is_active AND existing.reason NOT IN (
      'stripe_payment_incident','legacy_stripe_payment_incident',
      'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery')),
    reason=CASE
      WHEN existing.is_active AND existing.reason NOT IN (
        'stripe_payment_incident','legacy_stripe_payment_incident',
        'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
      ) THEN existing.reason
      ELSE EXCLUDED.reason
    END,
    updated_at=now(),
    released_at=CASE
      WHEN EXCLUDED.is_active OR (existing.is_active AND existing.reason NOT IN (
        'stripe_payment_incident','legacy_stripe_payment_incident',
        'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
      )) THEN NULL ELSE now() END,
    released_by_line_user_id=CASE
      WHEN EXCLUDED.is_active OR (existing.is_active AND existing.reason NOT IN (
        'stripe_payment_incident','legacy_stripe_payment_incident',
        'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'
      )) THEN NULL ELSE p_admin_line_user_id END;$new$;
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'reconcile_stripe_coin_order_wallet is missing';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN
    RAISE EXCEPTION 'independent financial hold preservation already installed';
  END IF;
  IF position(v_old IN v_def)=0 THEN
    RAISE EXCEPTION 'wallet reconciliation hold refresh differs from audited migration 009; stop for manual review';
  END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_wallet_reconciliation_hold_refresh$;


-- Keep the RPC response consistent with the preserved independent hold. The
-- admin UI must not be told holdRemains=false while another active hold blocks use.
DO $patch_wallet_reconciliation_hold_response$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text)');
  v_def text;
  v_old text := $old$      WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')));$old$;
  v_new text := $new$      WHERE po.payer_user_id=v_order.payer_user_id AND i.financial_status<>'reconciled')
      OR EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h
        WHERE h.user_id=v_order.payer_user_id AND h.is_active=true
          AND h.reason NOT IN ('stripe_payment_incident','legacy_stripe_payment_incident',
            'stripe_refund_dispute_wallet_reconciliation','stripe_paid_review_recovery'))));$new$;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'reconcile_stripe_coin_order_wallet is missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'wallet hold response already patched'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'wallet reconciliation response differs from audited migration 009'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_wallet_reconciliation_hold_response$;

COMMIT;
