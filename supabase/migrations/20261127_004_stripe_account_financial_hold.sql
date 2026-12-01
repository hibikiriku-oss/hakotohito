-- Fail-closed account-level coin-use hold for Stripe refund/dispute/payment incidents.
-- Administrative incident status is intentionally independent from financial reconciliation.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.users') IS NULL
     OR to_regclass('public.payment_orders') IS NULL
     OR to_regclass('public.stripe_payment_incidents') IS NULL
     OR to_regclass('public.coin_transactions') IS NULL
     OR to_regclass('public.payment_feature_settings') IS NULL THEN
    RAISE EXCEPTION 'Required coin/Stripe tables are missing';
  END IF;
  IF to_regprocedure('public.complete_match_with_fee(uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'complete_match_with_fee(uuid,text) is missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid='public.users'::regclass
    AND tgname='trg_global_mutation_gate' AND NOT tgisinternal AND tgenabled <> 'D') THEN
    RAISE EXCEPTION 'users global mutation gate trigger is missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid='public.stripe_payment_incidents'::regclass
    AND tgname='trg_global_mutation_gate' AND NOT tgisinternal AND tgenabled <> 'D') THEN
    RAISE EXCEPTION 'stripe_payment_incidents global mutation gate trigger is missing';
  END IF;
END;
$preflight$;

ALTER TABLE public.stripe_payment_incidents
  ADD COLUMN IF NOT EXISTS financial_status text NOT NULL DEFAULT 'unreconciled',
  ADD COLUMN IF NOT EXISTS financial_reconciled_at timestamptz,
  ADD COLUMN IF NOT EXISTS financial_reconciled_by_line_user_id text,
  ADD COLUMN IF NOT EXISTS financial_reconciliation_note text;

DO $financial_status_constraint$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.stripe_payment_incidents'::regclass
    AND conname='stripe_payment_incidents_financial_status_check') THEN
    ALTER TABLE public.stripe_payment_incidents ADD CONSTRAINT stripe_payment_incidents_financial_status_check
      CHECK (financial_status IN ('unreconciled','reconciled'));
  END IF;
END;
$financial_status_constraint$;

CREATE TABLE IF NOT EXISTS public.stripe_account_financial_holds (
  user_id uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE RESTRICT,
  is_active boolean NOT NULL DEFAULT true,
  reason text NOT NULL DEFAULT 'stripe_payment_incident',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  released_at timestamptz,
  released_by_line_user_id text
);
ALTER TABLE public.stripe_account_financial_holds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_account_financial_holds FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.stripe_account_financial_holds TO service_role;

CREATE TABLE IF NOT EXISTS public.stripe_payment_incident_financial_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  incident_id uuid NOT NULL REFERENCES public.stripe_payment_incidents(id) ON DELETE RESTRICT,
  admin_line_user_id text NOT NULL,
  action_type text NOT NULL CHECK (action_type='financially_reconciled'),
  note text NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.stripe_payment_incident_financial_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_payment_incident_financial_actions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON public.stripe_payment_incident_financial_actions TO service_role;

CREATE OR REPLACE FUNCTION public.refresh_stripe_account_financial_hold_for_incident()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_user_id uuid;
BEGIN
  SELECT po.payer_user_id INTO v_user_id
  FROM public.payment_orders po
  WHERE po.id = NEW.payment_order_id;
  IF v_user_id IS NULL THEN RETURN NEW; END IF;

  IF NEW.financial_status <> 'reconciled' THEN
    INSERT INTO public.stripe_account_financial_holds(user_id,is_active,reason,updated_at,released_at,released_by_line_user_id)
    VALUES (v_user_id,true,'stripe_payment_incident',now(),NULL,NULL)
    ON CONFLICT (user_id) DO UPDATE SET
      is_active=true, reason='stripe_payment_incident', updated_at=now(),
      released_at=NULL, released_by_line_user_id=NULL;
  ELSE
    UPDATE public.stripe_account_financial_holds h
    SET is_active=false, updated_at=now(), released_at=now(),
        released_by_line_user_id=NEW.financial_reconciled_by_line_user_id
    WHERE h.user_id=v_user_id
      AND NOT EXISTS (
        SELECT 1
        FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_user_id AND i.financial_status <> 'reconciled'
      );
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.refresh_stripe_account_financial_hold_for_incident() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.refresh_stripe_account_financial_hold_for_incident() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_zz_refresh_stripe_account_financial_hold
AFTER INSERT OR UPDATE
ON public.stripe_payment_incidents
FOR EACH ROW EXECUTE FUNCTION public.refresh_stripe_account_financial_hold_for_incident();

-- Re-open financial reconciliation if a materially new Stripe event updates an old incident.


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
  v_generation_mismatch boolean;
  v_current_generation bigint;
  v_details jsonb;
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

  v_session_mismatch := (p_actual_session_id IS NOT NULL
      AND v_order.stripe_checkout_session_id IS NOT NULL
      AND v_order.stripe_checkout_session_id IS DISTINCT FROM p_actual_session_id)
    OR (p_payment_intent_id IS NOT NULL
      AND v_order.stripe_payment_intent_id IS NOT NULL
      AND v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id);
  SELECT coin_purchase_generation INTO v_current_generation
  FROM public.payment_feature_settings WHERE id=1;
  v_generation_mismatch := v_order.coin_purchase_generation IS DISTINCT FROM v_current_generation;
  IF COALESCE(p_details ->> 'coin_purchase_generation','') <> '' THEN
    IF (p_details ->> 'coin_purchase_generation') !~ '^[0-9]+$' THEN
      v_generation_mismatch := true;
    ELSIF (p_details ->> 'coin_purchase_generation')::bigint IS DISTINCT FROM v_order.coin_purchase_generation THEN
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
  RETURN jsonb_build_object('success',true,'incidentType',v_incident_type,'sessionIdentityMismatch',v_session_mismatch);
END;
$function$;
ALTER FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.reset_financial_reconciliation_on_new_stripe_event()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
BEGIN
  IF NEW.stripe_event_id IS DISTINCT FROM OLD.stripe_event_id
     OR NEW.stripe_event_created IS DISTINCT FROM OLD.stripe_event_created THEN
    NEW.financial_status := 'unreconciled';
    NEW.financial_reconciled_at := NULL;
    NEW.financial_reconciled_by_line_user_id := NULL;
    NEW.financial_reconciliation_note := NULL;
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.reset_financial_reconciliation_on_new_stripe_event() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reset_financial_reconciliation_on_new_stripe_event() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_zz_reset_stripe_financial_reconciliation
BEFORE UPDATE OF stripe_event_id, stripe_event_created
ON public.stripe_payment_incidents
FOR EACH ROW EXECUTE FUNCTION public.reset_financial_reconciliation_on_new_stripe_event();

-- Backfill all existing incidents as unresolved financial exceptions.
INSERT INTO public.stripe_account_financial_holds(user_id,is_active,reason)
SELECT DISTINCT po.payer_user_id,true,'legacy_stripe_payment_incident'
FROM public.stripe_payment_incidents i
JOIN public.payment_orders po ON po.id=i.payment_order_id
WHERE i.financial_status <> 'reconciled'
ON CONFLICT (user_id) DO UPDATE SET is_active=true, reason='legacy_stripe_payment_incident', updated_at=now(), released_at=NULL;

CREATE OR REPLACE FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
BEGIN
  IF NEW.coin_balance < OLD.coin_balance
     AND COALESCE(current_setting('hakotohito.allow_mandatory_completion_fee', true),'') <> 'on'
     AND EXISTS (
       SELECT 1 FROM public.stripe_account_financial_holds h
       WHERE h.user_id=NEW.id AND h.is_active=true
     ) THEN
    RAISE EXCEPTION 'STRIPE_FINANCIAL_HOLD: コイン決済の確認中のため、通常のコイン消費を停止しています。'
      USING ERRCODE='P0001';
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_zz_guard_user_coin_balance_debit_for_stripe_hold
BEFORE UPDATE OF coin_balance ON public.users
FOR EACH ROW EXECUTE FUNCTION public.guard_user_coin_balance_debit_for_stripe_hold();

-- Mandatory completion fees remain chargeable: completion must not be blocked by a financial hold.
-- The special transaction-local flag is set only inside this fixed RPC, immediately before its fee debit.
DO $patch_completion$
DECLARE
  v_oid oid := to_regprocedure('public.complete_match_with_fee(uuid,text)');
  v_definition text;
  v_marker text := E'        UPDATE public.users\n        SET coin_balance = v_new_balance\n        WHERE id = v_payer_user_id;';
  v_replacement text := E'        PERFORM set_config(''hakotohito.allow_mandatory_completion_fee'', ''on'', true);\n        UPDATE public.users\n        SET coin_balance = v_new_balance\n        WHERE id = v_payer_user_id;\n        PERFORM set_config(''hakotohito.allow_mandatory_completion_fee'', ''off'', true);';
BEGIN
  v_definition := pg_get_functiondef(v_oid);
  IF position(v_marker IN v_definition)=0 THEN
    RAISE EXCEPTION 'Could not locate the exact mandatory completion-fee debit in complete_match_with_fee; manual review required';
  END IF;
  IF position(v_replacement IN v_definition)>0 THEN
    RAISE EXCEPTION 'Completion-fee hold exception appears already installed; inspect migration history';
  END IF;
  EXECUTE replace(v_definition,v_marker,v_replacement);
END;
$patch_completion$;

CREATE OR REPLACE FUNCTION public.reconcile_stripe_payment_incident_financially(
  p_incident_id uuid,
  p_admin_line_user_id text,
  p_note text,
  p_confirmed_in_stripe boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE v_incident public.stripe_payment_incidents%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_incident_id IS NULL OR NULLIF(btrim(p_admin_line_user_id),'') IS NULL
     OR NULLIF(btrim(p_note),'') IS NULL OR char_length(p_note)>2000
     OR p_confirmed_in_stripe IS DISTINCT FROM true THEN
    RETURN jsonb_build_object('success',false,'errorMessage','Stripe側の最新状態を確認した記録が必要です');
  END IF;
  SELECT * INTO v_incident FROM public.stripe_payment_incidents WHERE id=p_incident_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','決済事故が見つかりません'); END IF;
  IF v_incident.financial_status='reconciled' THEN
    RETURN jsonb_build_object('success',true,'alreadyReconciled',true);
  END IF;
  IF v_incident.incident_type LIKE 'refund:%'
     OR v_incident.incident_type LIKE 'dispute:%'
     OR v_incident.incident_type LIKE 'charge_refunded:%'
     OR v_incident.incident_type LIKE 'refund_reconciliation:%'
     OR v_incident.incident_type LIKE 'dispute_reconciliation:%'
     OR (v_incident.incident_type LIKE 'checkout_reconciliation:%'
       AND COALESCE(v_incident.details ->> 'session_identity_mismatch','false') = 'true') THEN
    RETURN jsonb_build_object('success',false,'errorMessage','返金・チャージバック案件の金融hold解除条件は未確定のため、自動解除できません。管理者による個別判断が必要です');
  END IF;
  UPDATE public.stripe_payment_incidents
  SET financial_status='reconciled', financial_reconciled_at=now(),
      financial_reconciled_by_line_user_id=p_admin_line_user_id,
      financial_reconciliation_note=btrim(p_note)
  WHERE id=p_incident_id;
  INSERT INTO public.stripe_payment_incident_financial_actions(
    incident_id,admin_line_user_id,action_type,note
  ) VALUES (p_incident_id,p_admin_line_user_id,'financially_reconciled',btrim(p_note));
  RETURN jsonb_build_object('success',true,'financialStatus','reconciled');
END;
$function$;
ALTER FUNCTION public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean) TO service_role;


-- Return a normal business error from the lesson-application path; the users-table
-- trigger remains the final guard for every direct balance writer.
DO $patch_lesson_application$
DECLARE
  v_oid oid := to_regprocedure('public.apply_to_lesson_offer(uuid,uuid,text)');
  v_definition text;
  v_marker text := E'  IF v_balance < 0 OR v_balance < v_charge THEN\n    RETURN jsonb_build_object(''success'', false, ''error'', ''講師のコイン残高が不足しているため成立できません'');\n  END IF;';
  v_replacement text := E'  IF EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h WHERE h.user_id=v_teacher_user_id AND h.is_active=true) THEN\n    RETURN jsonb_build_object(''success'', false, ''error'', ''決済確認中のため、現在コイン利用を停止しています。運営へお問い合わせください'');\n  END IF;\n' || v_marker;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'apply_to_lesson_offer(uuid,uuid,text) is missing'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position(v_marker IN v_definition)=0 THEN
    RAISE EXCEPTION 'apply_to_lesson_offer body differs from the audited contract; manual review required';
  END IF;
  EXECUTE replace(v_definition,v_marker,v_replacement);
END;
$patch_lesson_application$;

-- spend_coins_legacy is the common debit path. The balance trigger still protects
-- all other writers, while this check returns a controlled result for normal calls.
DO $patch_common_spend$
DECLARE
  v_oid oid := to_regprocedure('public.spend_coins_legacy(uuid,integer,text,text,text,uuid,uuid,uuid)');
  v_definition text;
  v_marker text := E'  IF NOT FOUND OR v_current_balance IS NULL THEN\n    RETURN QUERY SELECT false, NULL::integer,\n      ''ユーザーが見つからないか、残高を取得できません''::text;\n    RETURN;\n  END IF;';
  v_replacement text := E'  IF NOT FOUND OR v_current_balance IS NULL THEN\n    RETURN QUERY SELECT false, NULL::integer,\n      ''ユーザーが見つからないか、残高を取得できません''::text;\n    RETURN;\n  END IF;\n\n  IF EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h WHERE h.user_id=p_user_id AND h.is_active=true) THEN\n    RETURN QUERY SELECT false, v_current_balance, ''決済確認中のため、現在コイン利用を停止しています。運営へお問い合わせください''::text;\n    RETURN;\n  END IF;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'spend_coins_legacy(uuid,integer,text,text,text,uuid,uuid,uuid) is missing'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position(v_marker IN v_definition)=0 THEN
    RAISE EXCEPTION 'spend_coins_legacy body differs from the audited contract; manual review required';
  END IF;
  EXECUTE replace(v_definition,v_marker,v_replacement);
END;
$patch_common_spend$;


-- Prevent a purchase that was already in flight before a different order's
-- financial hold was activated from crediting the same account.
DO $patch_purchase_fulfillment_hold$
DECLARE
  v_oid oid := to_regprocedure('public.complete_stripe_coin_purchase(uuid,text,text,integer,text)');
  v_definition text;
  v_old_decl text := '  v_has_incident boolean := false;';
  v_new_decl text := '  v_has_incident boolean := false;\n  v_has_financial_hold boolean := false;';
  v_old_lookup text := E'  ) INTO v_has_incident;';
  v_new_lookup text := E'  ) INTO v_has_incident;\n\n  SELECT EXISTS (SELECT 1 FROM public.stripe_account_financial_holds h\n    WHERE h.user_id = v_order.payer_user_id AND h.is_active = true)\n  INTO v_has_financial_hold;';
  v_old_condition text := 'IF v_account_status IS DISTINCT FROM ''active'' OR v_has_incident THEN';
  v_new_condition text := 'IF v_account_status IS DISTINCT FROM ''active'' OR v_has_incident OR v_has_financial_hold THEN';
  v_old_reason text := 'CASE WHEN v_has_incident THEN ''payment_incident'' ELSE ''account_withdrawn'' END';
  v_new_reason text := 'CASE WHEN v_has_incident THEN ''payment_incident'' WHEN v_has_financial_hold THEN ''account_financial_hold'' ELSE ''account_withdrawn'' END';
  v_old_end text := E'    END IF;\n\n    UPDATE public.stripe_payment_incidents';
  v_new_end text := E'    END IF;\n\n    IF v_has_financial_hold AND NOT v_has_incident THEN\n      INSERT INTO public.stripe_payment_incidents (\n        payment_order_id, incident_type, stripe_payment_intent_id, amount_jpy, currency, details\n      ) VALUES (\n        v_order.id, ''account_financial_hold'', p_payment_intent_id, v_order.amount_jpy, ''jpy'',\n        jsonb_build_object(''reason'', ''payer_account_financial_hold'')\n      ) ON CONFLICT (payment_order_id, incident_type) DO NOTHING;\n    END IF;\n\n    UPDATE public.stripe_payment_incidents';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'complete_stripe_coin_purchase(uuid,text,text,integer,text) is missing'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position(v_new_decl IN v_definition)>0 OR position(v_new_condition IN v_definition)>0 THEN
    RAISE EXCEPTION 'Account-level hold in Stripe fulfillment appears already installed; inspect migration history';
  END IF;
  IF position(v_old_decl IN v_definition)=0 OR position(v_old_lookup IN v_definition)=0
     OR position(v_old_condition IN v_definition)=0 OR position(v_old_reason IN v_definition)=0
     OR position(v_old_end IN v_definition)=0 THEN
    RAISE EXCEPTION 'complete_stripe_coin_purchase body differs from audited V48 contract; manual review required';
  END IF;
  v_definition := replace(v_definition,v_old_decl,v_new_decl);
  v_definition := replace(v_definition,v_old_lookup,v_new_lookup);
  v_definition := replace(v_definition,v_old_condition,v_new_condition);
  v_definition := replace(v_definition,v_old_reason,v_new_reason);
  v_definition := replace(v_definition,v_old_end,v_new_end);
  EXECUTE v_definition;
END;
$patch_purchase_fulfillment_hold$;

COMMIT;
