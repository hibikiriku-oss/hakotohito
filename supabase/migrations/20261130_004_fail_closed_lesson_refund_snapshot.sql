-- Hakotohito audit fix: fail closed when a matched lesson has no fee snapshot.
-- A valid zero-fee lesson still has a snapshot row with fee_amount_coins=0
-- and coin_transaction_id=NULL. Missing snapshot is data corruption/legacy drift,
-- not evidence that no fee was charged.
-- Apply after 20261124_001_v48_source_linked_refunds_and_fee_lifecycle.sql
-- and 20261127_010_cancellation_refund_pending_state.sql.

BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $patch_lesson_cancel_fail_closed$
DECLARE
  v_oid oid := to_regprocedure('public.cancel_lesson_application_with_refund(uuid,uuid)');
  v_def text;
  v_old text := E'  SELECT s.coin_transaction_id INTO v_source_id\n  FROM public.lesson_fee_snapshots s\n  WHERE s.lesson_application_id=v_app.id;\n  IF v_source_id IS NOT NULL THEN\n    v_refund := public.refund_coin_transaction(v_source_id,''レッスン成立後キャンセル'');\n  ELSE\n    v_refund := jsonb_build_object(''success'',true,''refundAmount'',0,''alreadyRefunded'',false);\n  END IF;';
  v_new text := E'  SELECT s.coin_transaction_id, s.fee_amount_coins\n  INTO v_source_id, v_snapshot_fee_coins\n  FROM public.lesson_fee_snapshots s\n  WHERE s.lesson_application_id=v_app.id;\n  IF NOT FOUND THEN\n    RAISE EXCEPTION ''成立済みレッスンの手数料snapshotがありません。返金元を確認できないためキャンセルを確定できません。'';\n  END IF;\n  IF COALESCE(v_snapshot_fee_coins,0) > 0 AND v_source_id IS NULL THEN\n    RAISE EXCEPTION ''レッスン手数料snapshotに徴収元取引IDがありません。返金元を確認できないためキャンセルを確定できません。'';\n  END IF;\n  IF COALESCE(v_snapshot_fee_coins,0) = 0 AND v_source_id IS NOT NULL THEN\n    RAISE EXCEPTION ''手数料0円のsnapshotに徴収元取引IDが存在します。データ整合性を確認してください。'';\n  END IF;\n  IF v_source_id IS NOT NULL THEN\n    v_refund := public.refund_coin_transaction(v_source_id,''レッスン成立後キャンセル'');\n  ELSE\n    v_refund := jsonb_build_object(''success'',true,''refundAmount'',0,''alreadyRefunded'',false);\n  END IF;';
  v_decl text := E'  v_source_id uuid;\n  v_refund jsonb;';
  v_decl_new text := E'  v_source_id uuid;\n  v_snapshot_fee_coins integer;\n  v_refund jsonb;';
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'cancel_lesson_application_with_refund(uuid,uuid) is missing';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF position(v_new IN v_def) > 0 THEN
    RAISE EXCEPTION 'Lesson refund snapshot fail-closed guard is already installed';
  END IF;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Lesson cancellation function differs from reviewed V48 definition; inspect current pg_get_functiondef before patching';
  END IF;
  IF position(v_decl IN v_def) = 0 THEN
    RAISE EXCEPTION 'Lesson cancellation declaration block differs from reviewed V48 definition';
  END IF;
  v_def := replace(v_def, v_decl, v_decl_new);
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;
END;
$patch_lesson_cancel_fail_closed$;

NOTIFY pgrst, 'reload schema';
COMMIT;
