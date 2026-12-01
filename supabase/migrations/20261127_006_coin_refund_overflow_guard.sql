-- Make internal coin-fee refunds fail closed with an explicit, prechecked overflow result.
-- No partial cancellation or silent loss of a refund is permitted at the integer balance ceiling.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $patch_refund$
DECLARE
  v_oid oid := to_regprocedure('public.refund_coin_transaction(uuid,text)');
  v_definition text;
  v_declaration text := '  v_new_balance integer;';
  v_declaration_replacement text := '  v_new_balance bigint;';
  v_amount_declaration text := '  v_amount integer;';
  v_amount_declaration_replacement text := '  v_amount bigint;';
  v_old_block text := E'  v_amount := -v_source.amount::bigint;\n  UPDATE public.users\n  SET coin_balance = COALESCE(coin_balance,0) + v_amount\n  WHERE id = v_source.user_id\n  RETURNING coin_balance INTO v_new_balance;\n  IF NOT FOUND THEN RAISE EXCEPTION ''元の支払者ユーザーが見つかりません''; END IF;';
  v_new_block text := E'  v_amount := -v_source.amount::bigint;\n  IF v_amount <= 0 THEN RAISE EXCEPTION ''返金額が正しくありません''; END IF;\n  SELECT COALESCE(u.coin_balance,0) INTO v_balance\n  FROM public.users u WHERE u.id = v_source.user_id FOR UPDATE;\n  IF NOT FOUND THEN RAISE EXCEPTION ''元の支払者ユーザーが見つかりません''; END IF;\n  v_new_balance := v_balance::bigint + v_amount::bigint;\n  IF v_amount::bigint > 2147483647 OR v_new_balance > 2147483647 THEN\n    RAISE EXCEPTION ''COIN_REFUND_BALANCE_OVERFLOW: 返金残高が上限を超えるため、返金・キャンセルを保留しました。管理者確認が必要です。'' USING ERRCODE = ''22003'';\n  END IF;\n  UPDATE public.users SET coin_balance = v_new_balance::integer WHERE id = v_source.user_id;';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'refund_coin_transaction(uuid,text) is missing'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  v_definition := replace(v_definition,'-v_source.amount','-v_source.amount::bigint');
  IF position(v_declaration IN v_definition)=0 OR position(v_amount_declaration IN v_definition)=0 OR position(v_old_block IN v_definition)=0 THEN
    RAISE EXCEPTION 'refund_coin_transaction body differs from the audited V48 contract; manual review required';
  END IF;
  IF position(v_new_block IN v_definition)>0 THEN
    RAISE EXCEPTION 'Coin refund overflow guard appears already installed; inspect migration history';
  END IF;
  v_definition := replace(v_definition,v_declaration,v_declaration_replacement);
  v_definition := replace(v_definition,v_amount_declaration,v_amount_declaration_replacement);
  v_definition := replace(v_definition,v_old_block,v_new_block);
  v_definition := replace(v_definition,E'    v_source.user_id, v_amount, ''admin_adjustment'',',E'    v_source.user_id, v_amount::integer, ''admin_adjustment'',');
  v_definition := replace(v_definition,E'    v_new_balance, v_source.request_id, v_source.application_id,',E'    v_new_balance::integer, v_source.request_id, v_source.application_id,');
  EXECUTE v_definition;
END;
$patch_refund$;

COMMIT;
