-- Propagate deferred internal refunds all the way to existing cancellation APIs.
-- A successful cancellation is distinct from a refund actually credited to the wallet.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $patch_match_cancel_wrapper$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_match_with_notification_outbox(uuid,uuid,uuid,text)');
  v_def text;
  v_decl text := E'  v_result jsonb;\n  v_is_facility_actor boolean := false;';
  v_decl_new text := E'  v_result jsonb;\n  v_pending_refund_amount bigint := 0;\n  v_is_facility_actor boolean := false;';
  v_marker text := E'  IF COALESCE((v_result->>''success'')::boolean, false) IS NOT TRUE THEN\n    RETURN v_result;\n  END IF;\n\n  v_text := CASE';
  v_insert text := E'  IF COALESCE((v_result->>''success'')::boolean, false) IS NOT TRUE THEN\n    RETURN v_result;\n  END IF;\n\n  SELECT COALESCE(SUM(l.amount),0) INTO v_pending_refund_amount\n  FROM public.coin_refund_liabilities l\n  JOIN public.coin_transactions ct ON ct.id=l.source_transaction_id\n  LEFT JOIN public.application_attempts aa ON aa.application_id=ct.application_id AND aa.match_id=p_match_id\n  WHERE l.status=''pending'' AND (ct.match_id=p_match_id OR (ct.transaction_type=''direct_invite_fee'' AND aa.match_id=p_match_id));\n  v_result := v_result || jsonb_build_object(\n    ''refundPendingAmount'',v_pending_refund_amount,\n    ''refundPending'',v_pending_refund_amount>0);\n\n  v_text := CASE';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_match_with_notification_outbox(uuid,uuid,uuid,text) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_insert IN v_def)>0 THEN RAISE EXCEPTION 'match cancellation pending-refund propagation already installed'; END IF;
  IF position(v_decl IN v_def)=0 OR position(v_marker IN v_def)=0 THEN
    RAISE EXCEPTION 'match cancellation wrapper differs from reviewed V48 contract';
  END IF;
  v_def := replace(v_def,v_decl,v_decl_new);
  v_def := replace(v_def,v_marker,v_insert);
  EXECUTE v_def;
END;
$patch_match_cancel_wrapper$;

DO $patch_event_cancel_wrapper$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_notification_outbox(uuid,uuid,uuid)');
  v_def text;
  v_decl text := E'  v_result jsonb;\n  v_request public.performance_requests%ROWTYPE;';
  v_decl_new text := E'  v_result jsonb;\n  v_pending_refund_amount bigint := 0;\n  v_request public.performance_requests%ROWTYPE;';
  v_marker text := E'  IF COALESCE((v_result->>''success'')::boolean, false) IS NOT TRUE THEN\n    RETURN v_result;\n  END IF;\n\n  v_title := COALESCE(v_request.title, ''案件'');';
  v_insert text := E'  IF COALESCE((v_result->>''success'')::boolean, false) IS NOT TRUE THEN\n    RETURN v_result;\n  END IF;\n\n  SELECT COALESCE(SUM(l.amount),0) INTO v_pending_refund_amount\n  FROM public.coin_refund_liabilities l\n  JOIN public.coin_transactions ct ON ct.id=l.source_transaction_id\n  WHERE l.status=''pending'' AND ct.request_id=p_request_id;\n  v_result := v_result || jsonb_build_object(\n    ''refundPendingAmount'',v_pending_refund_amount,\n    ''refundPending'',v_pending_refund_amount>0);\n\n  v_title := COALESCE(v_request.title, ''案件'');';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_event_request_with_notification_outbox(uuid,uuid,uuid) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_insert IN v_def)>0 THEN RAISE EXCEPTION 'event cancellation pending-refund propagation already installed'; END IF;
  IF position(v_decl IN v_def)=0 OR position(v_marker IN v_def)=0 THEN
    RAISE EXCEPTION 'event cancellation wrapper differs from reviewed V48 contract';
  END IF;
  v_def := replace(v_def,v_decl,v_decl_new);
  v_def := replace(v_def,v_marker,v_insert);
  EXECUTE v_def;
END;
$patch_event_cancel_wrapper$;

DO $patch_event_initial_fee$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_refund_internal(uuid,uuid,boolean)');
  v_def text;
  v_old text := E'      UPDATE public.users\n      SET coin_balance =\n        COALESCE(coin_balance, 0) + v_initial_fee_amount\n      WHERE id = v_facility_user_id\n      RETURNING coin_balance INTO v_balance;\n\n      INSERT INTO public.coin_transactions (\n        user_id,\n        amount,\n        transaction_type,\n        description,\n        balance_after,\n        request_id,\n        idempotency_key\n      )\n      VALUES (\n        v_facility_user_id,\n        v_initial_fee_amount,\n        ''admin_adjustment'',\n        ''イベント全体キャンセルによる初回マッチング手数料返金'',\n        v_balance,\n        p_request_id,\n        v_initial_refund_key\n      );\n\n      v_refund_amount :=\n        v_refund_amount + v_initial_fee_amount;\n\n      v_initial_refund_amount := v_initial_fee_amount;';
  v_new text := E'      SELECT ct.id INTO v_source\n      FROM public.coin_transactions ct\n      WHERE ct.user_id=v_facility_user_id AND ct.request_id=p_request_id\n        AND ct.transaction_type=''match_fee'' AND ct.amount<0\n        AND ct.idempotency_key=''event_match_fee:'' || p_request_id::text\n      ORDER BY ct.created_at LIMIT 1;\n      IF v_source.id IS NULL THEN\n        RAISE EXCEPTION ''初回料金の返金元取引を特定できません。キャンセルを確定できません。'';\n      END IF;\n      v_source_refund := public.refund_coin_transaction(\n        v_source.id, ''イベント全体キャンセルによる初回マッチング手数料返金''\n      );\n      IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN\n        RAISE EXCEPTION ''初回料金の返金処理に失敗しました。キャンセルを確定できません。'';\n      END IF;\n      IF COALESCE((v_source_refund->>''alreadyRefunded'')::boolean,false) IS NOT TRUE THEN\n        v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);\n      END IF;\n      v_initial_refund_amount := COALESCE((v_source_refund->>''refundAmount'')::integer,0);';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_event_request_with_refund_internal(uuid,uuid,boolean) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(E'  v_refund_amount integer := 0;' IN v_def)=0
     OR position(E'  v_direct_refund_amount integer := 0;' IN v_def)=0
     OR position(E'  v_pending_direct_refund integer := 0;' IN v_def)=0 THEN
    RAISE EXCEPTION 'event refund accumulator declarations differ';
  END IF;
  v_def := replace(v_def,E'  v_refund_amount integer := 0;',E'  v_refund_amount bigint := 0;');
  v_def := replace(v_def,E'  v_direct_refund_amount integer := 0;',E'  v_direct_refund_amount bigint := 0;');
  v_def := replace(v_def,E'  v_pending_direct_refund integer := 0;',E'  v_pending_direct_refund bigint := 0;');
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'event initial-fee source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'event initial-fee block differs from reviewed V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_event_initial_fee$;

DO $patch_lesson_cancel$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_lesson_application_with_refund(uuid,uuid)');
  v_def text;
  v_marker text := E'  RETURN jsonb_build_object(''success'',true,''lessonApplicationId'',v_app.id,\n    ''refundAmount'',COALESCE((v_refund->>''refundAmount'')::integer,0),\n    ''balanceAfter'',v_refund->''balanceAfter'');';
  v_replacement text := E'  RETURN jsonb_build_object(''success'',true,''lessonApplicationId'',v_app.id,\n    ''refundAmount'',COALESCE((v_refund->>''refundAmount'')::integer,0),\n    ''refundPendingAmount'',COALESCE((v_refund->>''refundPendingAmount'')::integer,0),\n    ''refundPending'',COALESCE((v_refund->>''refundPending'')::boolean,false),\n    ''balanceAfter'',v_refund->''balanceAfter'');';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_lesson_application_with_refund(uuid,uuid) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_replacement IN v_def)>0 THEN RAISE EXCEPTION 'lesson cancellation pending-refund response already installed'; END IF;
  IF position(v_marker IN v_def)=0 THEN RAISE EXCEPTION 'lesson cancellation return block differs from reviewed V48 contract'; END IF;
  EXECUTE replace(v_def,v_marker,v_replacement);
END;
$patch_lesson_cancel$;


-- Record the Stripe order's refund status only after the administrator has
-- fetched and verified the complete current Stripe Refund collection.
DO $patch_order_refund_status$
DECLARE
  v_oid oid := to_regprocedure('public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text)');
  v_def text;
  v_marker text := E'  RETURN jsonb_build_object(''success'',true,''targetCoinAmount'',v_target,';
  v_replacement text := E'  IF p_action=''refund'' AND p_refunded_amount_jpy>0 THEN\n    UPDATE public.payment_orders SET\n      stripe_refund_amount_jpy=p_refunded_amount_jpy,\n      status=CASE WHEN p_refunded_amount_jpy>=amount_jpy THEN ''refunded'' ELSE ''partially_refunded'' END,\n      updated_at=now()\n    WHERE id=p_order_id;\n  END IF;\n  RETURN jsonb_build_object(''success'',true,''targetCoinAmount'',v_target,';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'reconcile_stripe_coin_order_wallet missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_replacement IN v_def)>0 THEN RAISE EXCEPTION 'Stripe order refund status update already installed'; END IF;
  IF position(v_marker IN v_def)=0 THEN RAISE EXCEPTION 'wallet reconciliation function differs from migration 007 contract'; END IF;
  EXECUTE replace(v_def,v_marker,v_replacement);
END;
$patch_order_refund_status$;

-- Debt settlement is a separately attested external event. It moves the amount
-- from debt to reversed in the accounting invariant, is idempotent, and NEVER
-- releases the financial hold by itself. A subsequent Stripe API reconciliation
-- must re-verify the current refund/dispute state before the hold can be released.
ALTER TABLE public.stripe_coin_financial_actions
  ADD COLUMN IF NOT EXISTS idempotency_key text;
CREATE UNIQUE INDEX IF NOT EXISTS stripe_coin_financial_actions_order_idem_uidx
  ON public.stripe_coin_financial_actions(payment_order_id,idempotency_key)
  WHERE idempotency_key IS NOT NULL;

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
  SELECT * INTO v_action FROM public.stripe_coin_financial_actions
  WHERE payment_order_id=p_order_id AND idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_action.action<>'debt_settled' OR v_action.coin_amount<>p_paid_coin_amount THEN
      RETURN jsonb_build_object('success',false,'errorMessage','同じ冪等キーが異なる精算内容に使用されています');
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
REVOKE ALL ON FUNCTION public.settle_stripe_coin_order_debt(uuid,text,integer,text) FROM PUBLIC,anon,authenticated,service_role;


-- The event-wide pending direct-invitation fee path also used to credit the
-- wallet directly. Route it through the same source-linked overflow-safe RPC.
DO $patch_event_pending_direct_invite$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_refund_internal(uuid,uuid,boolean)');
  v_def text;
  v_old text := E'      IF COALESCE(v_direct_fee_amount, 0) > 0 THEN\n        UPDATE public.users\n        SET coin_balance =\n          COALESCE(coin_balance, 0) + v_direct_fee_amount\n        WHERE id = v_facility_user_id\n        RETURNING coin_balance INTO v_balance;\n\n        INSERT INTO public.coin_transactions (\n          user_id,\n          amount,\n          transaction_type,\n          description,\n          balance_after,\n          request_id,\n          application_id,\n          idempotency_key\n        )\n        VALUES (\n          v_facility_user_id,\n          v_direct_fee_amount,\n          ''admin_adjustment'',\n          ''案件全体キャンセルによる未承認直接依頼手数料返金'',\n          v_balance,\n          p_request_id,\n          v_application.id,\n          v_direct_refund_key\n        );\n\n        v_refund_amount :=\n          v_refund_amount + v_direct_fee_amount;\n\n        v_direct_refund_amount :=\n          v_direct_refund_amount + v_direct_fee_amount;\n\n        v_pending_direct_refund :=\n          v_pending_direct_refund + v_direct_fee_amount;\n\n      END IF;';
  v_new text := E'      IF COALESCE(v_direct_fee_amount, 0) > 0 THEN\n        SELECT ct.id INTO v_source\n        FROM public.coin_transactions ct\n        WHERE ct.user_id=v_facility_user_id AND ct.request_id=p_request_id\n          AND ct.application_id=v_application.id AND ct.transaction_type=''direct_invite_fee''\n          AND ct.amount<0 AND ct.idempotency_key=''direct_invite_fee:'' || p_request_id::text || '':'' || v_application.performer_id::text\n        ORDER BY ct.created_at LIMIT 1;\n        IF v_source.id IS NULL THEN\n          RAISE EXCEPTION ''直接依頼手数料の返金元取引を特定できません。案件キャンセルを確定できません。'';\n        END IF;\n        v_source_refund := public.refund_coin_transaction(\n          v_source.id, ''案件全体キャンセルによる未承認直接依頼手数料返金''\n        );\n        IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN\n          RAISE EXCEPTION ''直接依頼手数料の返金に失敗しました。案件キャンセルを確定できません。'';\n        END IF;\n        v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);\n        v_direct_refund_amount := v_direct_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);\n        v_pending_direct_refund := v_pending_direct_refund + COALESCE((v_source_refund->>''refundAmount'')::integer,0) + COALESCE((v_source_refund->>''refundPendingAmount'')::integer,0);\n        v_direct_fee_amount := COALESCE((v_source_refund->>''refundAmount'')::integer,0);\n      END IF;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'event cancellation internal RPC missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'event pending direct-invite source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'event pending direct-invite refund block differs from reviewed V48 contract'; END IF;
  v_def := replace(v_def,E'    v_direct_fee_amount := 0;',E'    v_direct_fee_amount := 0;\n    v_source_refund := NULL;');
  v_def := replace(v_def,v_old,v_new);
  v_def := replace(v_def,
    E'          ''refundAmount'', COALESCE(v_direct_fee_amount, 0)\n        ));',
    E'          ''refundAmount'', COALESCE(v_direct_fee_amount, 0),\n          ''refundPendingAmount'', COALESCE((v_source_refund->>''refundPendingAmount'')::integer,0)\n        ));');
  EXECUTE v_def;
END;
$patch_event_pending_direct_invite$;

-- Performer-facing cancellation notice must distinguish a deferred facility
-- refund from a fee that was never collected.
DO $patch_event_cancel_notice$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_notification_outbox(uuid,uuid,uuid)');
  v_def text;
  v_old text := E'      v_text := CASE\n        WHEN COALESCE((v_notification->>''refundAmount'')::integer, 0) > 0\n          THEN ''案件「'' || COALESCE(v_notification->>''requestTitle'', v_title) ||\n            ''」のダイレクトオファーは施設による案件全体キャンセルのため取り消されました。施設には'' ||\n            (v_notification->>''refundAmount'') || ''コインが返金されました。''\n        ELSE ''案件「'' || COALESCE(v_notification->>''requestTitle'', v_title) ||\n            ''」のダイレクトオファーは施設による案件全体キャンセルのため取り消されました。マッチング未成立のため料金は徴収されておらず、返金はありません。''\n      END;';
  v_new text := E'      v_text := CASE\n        WHEN COALESCE((v_notification->>''refundPendingAmount'')::integer,0)>0\n          THEN ''案件「'' || COALESCE(v_notification->>''requestTitle'', v_title) ||\n            ''」のダイレクトオファーは施設による案件全体キャンセルのため取り消されました。施設への'' ||\n            (v_notification->>''refundPendingAmount'') || ''コインは残高上限のため返金待ちです。''\n        WHEN COALESCE((v_notification->>''refundAmount'')::integer, 0) > 0\n          THEN ''案件「'' || COALESCE(v_notification->>''requestTitle'', v_title) ||\n            ''」のダイレクトオファーは施設による案件全体キャンセルのため取り消されました。施設には'' ||\n            (v_notification->>''refundAmount'') || ''コインが返金されました。''\n        ELSE ''案件「'' || COALESCE(v_notification->>''requestTitle'', v_title) ||\n            ''」のダイレクトオファーは施設による案件全体キャンセルのため取り消されました。マッチング未成立のため料金は徴収されておらず、返金はありません。''\n      END;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'event cancellation wrapper missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'event cancellation notice pending-refund wording already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'event cancellation notification block differs from reviewed contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_event_cancel_notice$;


-- Replace remaining direct wallet credits in the individual-match cancellation
-- RPC with source-linked, overflow-safe refunds. The final V48 source sweep then
-- sees the linked refund and remains idempotent.
DO $patch_match_direct_invite_refund$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_match_with_direct_invite_refund(uuid,uuid)');
  v_def text;
  v_old text := E'      UPDATE public.users\n      SET coin_balance =\n        COALESCE(coin_balance, 0) + v_direct_fee_refund_amount\n      WHERE id = v_facility_user_id\n      RETURNING coin_balance INTO v_balance;\n\n      INSERT INTO public.coin_transactions (\n        user_id, amount, transaction_type, description,\n        balance_after, request_id, application_id,\n        match_id, idempotency_key\n      )\n      VALUES (\n        v_facility_user_id,\n        v_direct_fee_refund_amount,\n        ''admin_adjustment'',\n        ''直接依頼のマッチングキャンセルによる直接依頼手数料返金'',\n        v_balance,\n        v_match.request_id,\n        v_application.id,\n        v_match.id,\n        v_direct_refund_key\n      );\n\n      v_refund_amount :=\n        v_refund_amount + v_direct_fee_refund_amount;';
  v_new text := E'      SELECT ct.id INTO v_source\n      FROM public.coin_transactions ct\n      WHERE ct.user_id=v_facility_user_id AND ct.request_id=v_request_id\n        AND ct.application_id=v_application.id AND ct.transaction_type=''direct_invite_fee''\n        AND ct.amount<0 AND (ct.match_id=v_match.id OR ct.idempotency_key=''direct_invite_fee:'' || v_request_id::text || '':'' || v_application.performer_id::text)\n      ORDER BY ct.created_at DESC LIMIT 1;\n      IF v_source.id IS NULL THEN RAISE EXCEPTION ''直接依頼手数料の返金元取引を特定できません''; END IF;\n      v_source_refund := public.refund_coin_transaction(v_source.id,''直接依頼のマッチングキャンセルによる直接依頼手数料返金'');\n      IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION ''直接依頼手数料の返金に失敗しました''; END IF;\n      v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_match_with_direct_invite_refund missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(E'  v_refund_amount integer := 0;' IN v_def)=0 THEN RAISE EXCEPTION 'match refund accumulator declaration differs'; END IF;
  v_def := replace(v_def,E'  v_refund_amount integer := 0;',E'  v_refund_amount bigint := 0;');
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'match direct-invite source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'match direct-invite refund block differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_match_direct_invite_refund$;

DO $patch_match_standard_fee_refund$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_match_with_direct_invite_refund(uuid,uuid)');
  v_def text;
  v_old text := E'      UPDATE public.users\n      SET coin_balance =\n        COALESCE(coin_balance, 0) + v_match_fee_refund_amount\n      WHERE id = v_facility_user_id\n      RETURNING coin_balance INTO v_balance;\n\n      INSERT INTO public.coin_transactions (\n        user_id, amount, transaction_type, description,\n        balance_after, request_id, application_id,\n        match_id, idempotency_key\n      )\n      VALUES (\n        v_facility_user_id,\n        v_match_fee_refund_amount,\n        ''admin_adjustment'',\n        ''マッチングキャンセルによる成立手数料返金'',\n        v_balance,\n        v_match.request_id,\n        CASE\n          WHEN v_has_direct_application THEN v_application.id\n          ELSE v_match_fee_application_id\n        END,\n        v_match.id,\n        v_match_refund_key\n      );\n\n      v_refund_amount :=\n        v_refund_amount + v_match_fee_refund_amount;';
  v_new text := E'      SELECT ct.id INTO v_source\n      FROM public.coin_transactions ct\n      WHERE ct.user_id=v_facility_user_id AND ct.match_id=v_match.id\n        AND ct.transaction_type=''match_fee'' AND ct.amount<0\n      ORDER BY ct.created_at LIMIT 1;\n      IF v_source.id IS NULL THEN RAISE EXCEPTION ''成立手数料の返金元取引を特定できません''; END IF;\n      v_source_refund := public.refund_coin_transaction(v_source.id,''マッチングキャンセルによる成立手数料返金'');\n      IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION ''成立手数料の返金に失敗しました''; END IF;\n      v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_match_with_direct_invite_refund missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'match standard-fee source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'match standard-fee refund block differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_match_standard_fee_refund$;

DO $patch_match_event_fee_refund$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_match_with_direct_invite_refund(uuid,uuid)');
  v_def text;
  v_old text := E'        UPDATE public.users\n        SET coin_balance =\n          COALESCE(coin_balance, 0) + v_fee_refund_amount\n        WHERE id = v_facility_user_id\n        RETURNING coin_balance INTO v_balance;\n\n        INSERT INTO public.coin_transactions (\n          user_id, amount, transaction_type, description,\n          balance_after, request_id, application_id,\n          match_id, idempotency_key\n        )\n        VALUES (\n          v_facility_user_id,\n          v_fee_refund_amount,\n          ''admin_adjustment'',\n          v_event_fee_description,\n          v_balance,\n          v_match.request_id,\n          CASE\n            WHEN v_has_direct_application THEN v_application.id\n            ELSE v_match.application_id\n          END,\n          v_match.id,\n          v_fee_refund_key\n        );\n\n        v_refund_amount :=\n          v_refund_amount + v_fee_refund_amount;';
  v_new text := E'        SELECT ct.id INTO v_source\n        FROM public.coin_transactions ct\n        WHERE ct.user_id=v_facility_user_id AND ct.request_id=v_request_id\n          AND ct.match_id=v_match.id AND ct.transaction_type=v_event_fee_type AND ct.amount<0\n        ORDER BY ct.created_at LIMIT 1;\n        IF v_source.id IS NULL THEN RAISE EXCEPTION ''イベント参加手数料の返金元取引を特定できません''; END IF;\n        v_source_refund := public.refund_coin_transaction(v_source.id,v_event_fee_description);\n        IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION ''イベント参加手数料の返金に失敗しました''; END IF;\n        v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'cancel_match_with_direct_invite_refund missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'match event-fee source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'match event-fee refund block differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_match_event_fee_refund$;

-- Event-wide cancellation legacy event/rental and accepted direct-invite fees
-- are also routed through refund_coin_transaction to avoid integer overflow.
DO $patch_event_participation_fee_refund$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_refund_internal(uuid,uuid,boolean)');
  v_def text;
  v_old text := E'        UPDATE public.users\n        SET coin_balance =\n          COALESCE(coin_balance, 0) + v_fee_refund_amount\n        WHERE id = v_facility_user_id\n        RETURNING coin_balance INTO v_balance;\n\n        INSERT INTO public.coin_transactions (\n          user_id,\n          amount,\n          transaction_type,\n          description,\n          balance_after,\n          request_id,\n          application_id,\n          match_id,\n          idempotency_key\n        )\n        VALUES (\n          v_facility_user_id,\n          v_fee_refund_amount,\n          ''admin_adjustment'',\n          CASE\n            WHEN v_request.request_type = ''rental''\n              THEN ''レンタル案件全体キャンセルによる手数料返金''\n            ELSE ''イベント全体キャンセルによる参加手数料返金''\n          END,\n          v_balance,\n          p_request_id,\n          v_match.application_id,\n          v_match.id,\n          v_fee_refund_key\n        );\n\n        v_refund_amount :=\n          v_refund_amount + v_fee_refund_amount;';
  v_new text := E'        SELECT ct.id INTO v_source\n        FROM public.coin_transactions ct\n        WHERE ct.user_id=v_facility_user_id AND ct.request_id=p_request_id\n          AND ct.match_id=v_match.id AND ct.transaction_type=v_fee_type AND ct.amount<0\n        ORDER BY ct.created_at LIMIT 1;\n        IF v_source.id IS NULL THEN RAISE EXCEPTION ''イベント参加手数料の返金元取引を特定できません''; END IF;\n        v_source_refund := public.refund_coin_transaction(v_source.id,CASE WHEN v_request.request_type=''rental'' THEN ''レンタル案件全体キャンセルによる手数料返金'' ELSE ''イベント全体キャンセルによる参加手数料返金'' END);\n        IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION ''イベント参加手数料の返金に失敗しました''; END IF;\n        v_refund_amount := v_refund_amount + COALESCE((v_source_refund->>''refundAmount'')::integer,0);';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'event cancellation internal RPC missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'event participation-fee source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'event participation-fee refund block differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_event_participation_fee_refund$;

DO $patch_event_accepted_direct_invite_refund$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_event_request_with_refund_internal(uuid,uuid,boolean)');
  v_def text;
  v_old text := E'            UPDATE public.users\n            SET coin_balance =\n              COALESCE(coin_balance, 0) + v_direct_fee_amount\n            WHERE id = v_facility_user_id\n            RETURNING coin_balance INTO v_balance;\n\n            INSERT INTO public.coin_transactions (\n              user_id,\n              amount,\n              transaction_type,\n              description,\n              balance_after,\n              request_id,\n              application_id,\n              match_id,\n              idempotency_key\n            )\n            VALUES (\n              v_facility_user_id,\n              v_direct_fee_amount,\n              ''admin_adjustment'',\n              ''イベント全体キャンセルによる直接依頼手数料返金'',\n              v_balance,\n              p_request_id,\n              v_application.id,\n              v_match.id,\n              v_direct_refund_key\n            );\n\n            v_refund_amount :=\n              v_refund_amount + v_direct_fee_amount;\n\n            v_direct_refund_amount :=\n              v_direct_refund_amount + v_direct_fee_amount;';
  v_new text := E'            SELECT ct.id INTO v_source\n            FROM public.coin_transactions ct\n            WHERE ct.user_id=v_facility_user_id AND ct.request_id=p_request_id\n              AND ct.application_id=v_application.id AND ct.transaction_type=''direct_invite_fee''\n              AND ct.amount<0 AND (ct.match_id=v_match.id OR ct.idempotency_key=''direct_invite_fee:'' || p_request_id::text || '':'' || v_application.performer_id::text)\n            ORDER BY ct.created_at DESC LIMIT 1;\n            IF v_source.id IS NULL THEN RAISE EXCEPTION ''直接依頼手数料の返金元取引を特定できません''; END IF;\n            v_source_refund := public.refund_coin_transaction(v_source.id,''イベント全体キャンセルによる直接依頼手数料返金'');\n            IF COALESCE((v_source_refund->>''success'')::boolean,false) IS NOT TRUE THEN RAISE EXCEPTION ''直接依頼手数料の返金に失敗しました''; END IF;\n            v_direct_fee_amount := COALESCE((v_source_refund->>''refundAmount'')::integer,0);\n            v_refund_amount := v_refund_amount + v_direct_fee_amount;\n            v_direct_refund_amount := v_direct_refund_amount + v_direct_fee_amount;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'event cancellation internal RPC missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'event accepted direct-invite source refund already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'event accepted direct-invite refund block differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_event_accepted_direct_invite_refund$;


-- Account withdrawal reuses the cancellation/refund helpers. Preserve pending
-- refunds in its result and avoid telling the counterparty that a deferred
-- direct-invite refund has already been credited.
DO $patch_withdrawal_refund_pending$
DECLARE
  v_oid oid := to_regprocedure('public.withdraw_user_account(text)');
  v_def text;
  v_decl text := E'  v_actual_fee integer;\n  v_fee_source_id uuid;';
  v_decl_new text := E'  v_actual_fee integer;\n  v_actual_refund_amount bigint := 0;\n  v_pending_invite_refund bigint := 0;\n  v_total_refund_amount bigint := 0;\n  v_refund_pending_amount bigint := 0;\n  v_fee_source_id uuid;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'withdraw_user_account(text) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_decl_new IN v_def)>0 THEN RAISE EXCEPTION 'withdrawal pending-refund accounting already installed'; END IF;
  IF position(v_decl IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal declaration differs from V48 contract'; END IF;
  v_def := replace(v_def,v_decl,v_decl_new);
  IF position(E'  v_refund_amount integer;' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal refund amount declaration differs'; END IF;
  v_def := replace(v_def,E'  v_refund_amount integer;',E'  v_refund_amount bigint := 0;');
  IF position(E'  v_total_refund_amount bigint := 0;' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal total refund declaration missing'; END IF;
  IF position(E'      v_refund_amount := COALESCE((v_cancel_result->>''refundAmount'')::integer, 0);' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal cancellation result marker missing'; END IF;
  v_def := replace(v_def,
    E'      v_refund_amount := COALESCE((v_cancel_result->>''refundAmount'')::integer, 0);',
    E'      v_refund_amount := COALESCE((v_cancel_result->>''refundAmount'')::integer, 0);\n      v_total_refund_amount := v_total_refund_amount + COALESCE((v_cancel_result->>''refundAmount'')::bigint,0);\n      v_refund_pending_amount := v_refund_pending_amount + COALESCE((v_cancel_result->>''refundPendingAmount'')::bigint,0);');
  IF position(E'COALESCE(v_refund_result.error_message, v_invite.application_id::text)' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal direct-invite refund marker missing'; END IF;
  v_def := replace(v_def,
    E'      IF NOT COALESCE(v_refund_result.success, false) THEN\n        RAISE EXCEPTION ''退会時の未成立直接依頼返金に失敗しました: %'',\n          COALESCE(v_refund_result.error_message, v_invite.application_id::text);\n      END IF;',
    E'      IF NOT COALESCE(v_refund_result.success, false) THEN\n        RAISE EXCEPTION ''退会時の未成立直接依頼返金に失敗しました: %'',\n          COALESCE(v_refund_result.error_message, v_invite.application_id::text);\n      END IF;\n      v_actual_refund_amount := 0;\n      v_pending_invite_refund := 0;\n      SELECT COALESCE(SUM(ct.amount),0) INTO v_actual_refund_amount\n      FROM public.coin_transactions ct WHERE ct.source_transaction_id=v_fee_source_id AND ct.amount>0;\n      SELECT COALESCE(SUM(l.amount),0) INTO v_pending_invite_refund\n      FROM public.coin_refund_liabilities l WHERE l.source_transaction_id=v_fee_source_id AND l.status=''pending'';\n      IF NOT v_refund_exists THEN\n        v_refund_amount := v_refund_amount + v_actual_refund_amount;\n        v_total_refund_amount := v_total_refund_amount + v_actual_refund_amount;\n        v_refund_pending_amount := v_refund_pending_amount + v_pending_invite_refund;\n      END IF;');
  IF position(E'      IF NOT v_refund_exists AND COALESCE(v_actual_fee, 0) > 0\n         AND v_invite.recipient_line_user_id IS NOT NULL' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal refund notification condition missing'; END IF;
  v_def := replace(v_def,
    E'      IF NOT v_refund_exists AND COALESCE(v_actual_fee, 0) > 0\n         AND v_invite.recipient_line_user_id IS NOT NULL',
    E'      IF NOT v_refund_exists AND (v_actual_refund_amount > 0 OR v_pending_invite_refund > 0)\n         AND v_invite.recipient_line_user_id IS NOT NULL');
  IF position(E'            ''refundAmount'', v_actual_fee\n          )' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal refund notification fields missing'; END IF;
  v_def := replace(v_def,
    E'            ''refundAmount'', v_actual_fee\n          )',
    E'            ''refundAmount'', v_actual_refund_amount,\n            ''refundPendingAmount'', v_pending_invite_refund\n          )');
  IF position(E'    ''cancelledMatchCount'', v_cancelled_count,' IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal result return marker missing'; END IF;
  v_def := replace(v_def,
    E'    ''cancelledMatchCount'', v_cancelled_count,',
    E'    ''cancelledMatchCount'', v_cancelled_count,\n    ''refundAmount'', v_total_refund_amount,\n    ''refundPendingAmount'', v_refund_pending_amount,');
  EXECUTE v_def;
END;
$patch_withdrawal_refund_pending$;

DO $patch_withdrawal_refund_notice$
DECLARE
  v_oid oid := to_regprocedure('public.withdraw_user_account_with_notification_outbox(text)');
  v_def text;
  v_old text := E'    v_text := ''演奏者が退会したため、ダイレクトオファーは取り消されました。案件：'' ||\n      COALESCE(v_item->>''requestTitle'', ''案件'') ||\n      CASE WHEN v_refund_amount > 0\n        THEN E''\\n直接依頼手数料'' || v_refund_amount::text || ''コインを施設へ返金しました。''\n        ELSE E''\\nマッチング成立前の手数料徴収はなく、返金はありません。'' END;';
  v_new text := E'    v_text := ''演奏者が退会したため、ダイレクトオファーは取り消されました。案件：'' ||\n      COALESCE(v_item->>''requestTitle'', ''案件'') ||\n      CASE WHEN COALESCE((v_item->>''refundPendingAmount'')::integer,0)>0\n        THEN E''\\n直接依頼手数料'' || (v_item->>''refundPendingAmount'') || ''コインは残高上限のため返金待ちです。''\n        WHEN v_refund_amount > 0\n        THEN E''\\n直接依頼手数料'' || v_refund_amount::text || ''コインを施設へ返金しました。''\n        ELSE E''\\nマッチング成立前の手数料徴収はなく、返金はありません。'' END;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'withdraw_user_account_with_notification_outbox(text) missing'; END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def)>0 THEN RAISE EXCEPTION 'withdrawal pending-refund notification already installed'; END IF;
  IF position(v_old IN v_def)=0 THEN RAISE EXCEPTION 'withdrawal direct-invite notification differs from V48 contract'; END IF;
  EXECUTE replace(v_def,v_old,v_new);
END;
$patch_withdrawal_refund_notice$;


-- Financial hold trigger must include order-level coin debt and paid-but-
-- unfulfilled JPY remainder. This prevents any independent incident status
-- update from releasing a wallet that still has a financial obligation.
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
  FROM public.payment_orders po WHERE po.id=NEW.payment_order_id;
  IF v_user_id IS NULL THEN RETURN NEW; END IF;
  IF NEW.financial_status<>'reconciled' THEN
    INSERT INTO public.stripe_account_financial_holds(user_id,is_active,reason,updated_at,released_at,released_by_line_user_id)
    VALUES (v_user_id,true,'stripe_payment_incident',now(),NULL,NULL)
    ON CONFLICT (user_id) DO UPDATE SET
      is_active=true,reason='stripe_payment_incident',updated_at=now(),released_at=NULL,released_by_line_user_id=NULL;
  ELSE
    SELECT
      EXISTS (SELECT 1 FROM public.stripe_payment_incidents i
        JOIN public.payment_orders po ON po.id=i.payment_order_id
        WHERE po.payer_user_id=v_user_id AND i.financial_status<>'reconciled')
      OR EXISTS (SELECT 1 FROM public.stripe_coin_order_reversals r
        WHERE r.payer_user_id=v_user_id AND (r.debt_remaining>0 OR r.unfulfilled_paid_amount_jpy>0))
      INTO v_blocked;
    UPDATE public.stripe_account_financial_holds h
    SET is_active=v_blocked,updated_at=now(),
      released_at=CASE WHEN v_blocked THEN NULL ELSE now() END,
      released_by_line_user_id=CASE WHEN v_blocked THEN NULL ELSE NEW.financial_reconciled_by_line_user_id END
    WHERE h.user_id=v_user_id;
  END IF;
  RETURN NEW;
END;
$function$;
ALTER FUNCTION public.refresh_stripe_account_financial_hold_for_incident() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.refresh_stripe_account_financial_hold_for_incident() FROM PUBLIC,anon,authenticated;

COMMIT;
