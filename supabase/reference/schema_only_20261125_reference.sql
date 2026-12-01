


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE SCHEMA IF NOT EXISTS "public";


ALTER SCHEMA "public" OWNER TO "pg_database_owner";


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE OR REPLACE FUNCTION "public"."accept_application_with_coins"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") RETURNS TABLE("success" boolean, "match_id" "uuid", "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_result record;
  v_balance integer;
BEGIN
  SELECT * INTO v_result
  FROM public.accept_application_with_coins_pre_reward_fee_v48(
    p_request_id, p_application_id, p_facility_user_id
  );
  IF NOT COALESCE(v_result.success, false) THEN
    RETURN QUERY SELECT false, v_result.match_id, v_result.balance_after, v_result.error_message;
    RETURN;
  END IF;

  PERFORM public.charge_event_match_transaction_fee_at_match(v_result.match_id);
  PERFORM public.charge_performance_reward_fee_at_match(v_result.match_id);

  SELECT u.coin_balance INTO v_balance
  FROM public.users u
  WHERE u.id = p_facility_user_id;
  RETURN QUERY SELECT true, v_result.match_id, v_balance, NULL::text;
END;
$$;


ALTER FUNCTION "public"."accept_application_with_coins"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."accept_application_with_coins_pre_reward_fee_v48"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") RETURNS TABLE("success" boolean, "match_id" "uuid", "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_facility_id uuid;
  v_request_status text;
  v_request_type text;
  v_max_participants integer;
  v_participation_fee integer;
  v_rental_fee integer;

  v_application_performer_id uuid;
  v_application_band_id uuid;
  v_prelock_band_id uuid;
  v_application_status text;
  v_application_source text;

  v_band_status text;
  v_match_id uuid;

  v_participant_count integer := 1;
  v_participant_performer_ids uuid[] := ARRAY[]::uuid[];

  v_active_count bigint := 0;

  v_coin_result record;
  v_idempotency_key text;
  v_event boolean;
  v_first_event_match boolean := false;
  v_facility_balance integer;
  v_attempt public.application_attempts%ROWTYPE;
  v_performer_user_id uuid;
  v_required_application_fee integer := 10;
  v_required_match_fee integer := 100;

  v_invite record;
  v_original_fee record;
  v_refund_key text;
  v_refund_amount integer;
  v_refund_balance integer;
BEGIN
    PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT
    pr.facility_id,
    pr.status,
    pr.request_type,
    pr.max_participants,
    pr.participation_fee,
    pr.rental_fee
  INTO
    v_facility_id,
    v_request_status,
    v_request_type,
    v_max_participants,
    v_participation_fee,
    v_rental_fee
  FROM public.performance_requests pr
  JOIN public.facilities f
    ON f.id = pr.facility_id
  WHERE pr.id = p_request_id
    AND f.user_id = p_facility_user_id
  FOR UPDATE OF pr;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      'この案件はこの施設のものではありません'::text;
    RETURN;
  END IF;

  v_event := v_request_type IN (
    'live', 'festival', 'session', 'rental'
  );

  -- 通常案件とイベントで募集状態の扱いを分ける
  IF v_event THEN
    IF v_request_status NOT IN ('open', 'matched') THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この募集は終了しています'::text;
      RETURN;
    END IF;
  ELSE
    IF v_request_status <> 'open' THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この案件はすでにマッチング済み、または募集終了しています'::text;
      RETURN;
    END IF;
  END IF;

  -- ② 応募のband_idを先に読み取る（ここではロックしない）
  SELECT a.band_id
  INTO v_prelock_band_id
  FROM public.applications a
  WHERE a.id = p_application_id
    AND a.request_id = p_request_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募情報が見つかりません'::text;
    RETURN;
  END IF;

  -- ③ バンド応募の場合、バンド行をロック
  IF v_prelock_band_id IS NOT NULL THEN
    SELECT b.status
    INTO v_band_status
    FROM public.bands b
    WHERE b.id = v_prelock_band_id
    FOR UPDATE;

    IF NOT FOUND OR v_band_status <> 'active' THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'このバンドは現在活動していません'::text;
      RETURN;
    END IF;
  END IF;

  -- ④ 応募レコードをロック
  SELECT
    a.performer_id,
    a.status,
    a.band_id,
    a.source
  INTO
    v_application_performer_id,
    v_application_status,
    v_application_band_id,
    v_application_source
  FROM public.applications a
  WHERE a.id = p_application_id
    AND a.request_id = p_request_id
  FOR UPDATE OF a;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募情報が見つかりません'::text;
    RETURN;
  END IF;

  IF v_application_band_id IS DISTINCT FROM v_prelock_band_id THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募情報が更新されています。もう一度確認してください'::text;
    RETURN;
  END IF;

  IF v_application_status <> 'pending' THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      'この応募はすでに処理されています'::text;
    RETURN;
  END IF;

  SELECT * INTO v_attempt
  FROM public.application_attempts aa
  WHERE aa.application_id = p_application_id
    AND aa.status = 'pending'
  ORDER BY aa.started_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募試行情報が見つかりません。運営にお問い合わせください'::text;
    RETURN;
  END IF;

  IF v_attempt.expires_at <= now() THEN
    UPDATE public.application_attempts
    SET status = 'expired', updated_at = now()
    WHERE id = v_attempt.id;
    UPDATE public.applications SET status = 'rejected'
    WHERE id = p_application_id AND status = 'pending';
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募期限の7日間が経過しています'::text;
    RETURN;
  END IF;

  IF v_application_source NOT IN ('performer_apply', 'band_apply')
     OR v_attempt.fee_type <> 'application_fee'
     OR v_attempt.source IS DISTINCT FROM v_application_source THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募の課金情報が一致しません'::text;
    RETURN;
  END IF;

  SELECT p.user_id INTO v_performer_user_id
  FROM public.performers p
  WHERE p.id = v_application_performer_id;

  IF NOT FOUND OR v_attempt.payer_user_id IS DISTINCT FROM v_performer_user_id THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募者の課金ユーザーを確認できません'::text;
    RETURN;
  END IF;

  SELECT COALESCE(s.application_fee_coins, 10),
         COALESCE(s.match_fee_coins, 100)
  INTO v_required_application_fee, v_required_match_fee
  FROM public.coin_rate_settings s
  WHERE s.id = 1;

  IF v_required_application_fee < 1 OR v_required_application_fee > 1000000
     OR v_required_match_fee < 1 OR v_required_match_fee > 1000000
     OR v_attempt.fee_amount < 1 OR v_attempt.fee_amount > 1000000 THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '手数料設定が不正です'::text;
    RETURN;
  END IF;

  -- ⑤ 応募試行に保存された提出時点の参加者スナップショットを使用する。
  -- 採用時点のband_membersを再読込して応募条件を変化させない。
  IF v_attempt.participant_snapshot_available IS DISTINCT FROM true
     OR COALESCE(cardinality(v_attempt.participant_performer_ids), 0) < 1 THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募時の参加者スナップショットがないため採用できません。応募を再確認してください'::text;
    RETURN;
  END IF;

  IF v_attempt.band_id IS DISTINCT FROM v_application_band_id
     OR v_attempt.performer_id IS DISTINCT FROM v_application_performer_id THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募試行と応募内容が一致しません'::text;
    RETURN;
  END IF;

  IF v_application_band_id IS NOT NULL
     AND v_attempt.band_snapshot_available IS DISTINCT FROM true THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募時のバンド情報がないため採用できません'::text;
    RETURN;
  END IF;

  v_participant_performer_ids := v_attempt.participant_performer_ids;
  v_participant_count := cardinality(v_participant_performer_ids);

  -- ⑥ 同じ案件で有効なマッチングが重複しないよう確認
  IF v_application_band_id IS NOT NULL THEN
    IF EXISTS (
      SELECT 1
      FROM public.matches AS m
      WHERE m.request_id = p_request_id
        AND m.band_id = v_application_band_id
        AND m.status = 'active'
    ) THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'このバンドはすでにマッチング済みです'::text;
      RETURN;
    END IF;
  ELSE
    IF EXISTS (
      SELECT 1
      FROM public.matches AS m
      WHERE m.request_id = p_request_id
        AND m.performer_id = v_application_performer_id
        AND m.band_id IS NULL
        AND m.status = 'active'
    ) THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この演奏者はすでにマッチング済みです'::text;
      RETURN;
    END IF;
  END IF;

  -- ⑦ イベント・レンタルの定員を参加人数合計で判定
  IF v_event THEN

    SELECT COALESCE(SUM(m.participant_count), 0)::bigint
    INTO v_active_count
    FROM public.matches m
    WHERE m.request_id = p_request_id
      AND m.status = 'active'
      AND m.performance_status IS DISTINCT FROM 'cancelled';

    IF v_max_participants IS NOT NULL THEN

      IF v_active_count >= v_max_participants THEN
        UPDATE public.performance_requests
        SET status = 'matched'
        WHERE id = p_request_id;

        RETURN QUERY SELECT
          false, NULL::uuid, NULL::integer,
          '募集定員に達しています'::text;
        RETURN;
      END IF;

      IF v_active_count + v_participant_count > v_max_participants THEN
        RETURN QUERY SELECT
          false, NULL::uuid, NULL::integer,
          '今回の応募人数では募集定員を超えるため採用できません'::text;
        RETURN;
      END IF;

    END IF;
  END IF;

  -- ⑧ マッチングを作成
  -- application_id に採用した応募IDを保存する
  INSERT INTO public.matches (
    request_id,
    application_id,
    performer_id,
    band_id,
    status,
    completion_fee_eligible,
    participant_count,
    participant_performer_ids
  )
  VALUES (
    p_request_id,
    p_application_id,
    v_application_performer_id,
    v_application_band_id,
    'active',
    true,
    v_participant_count,
    v_participant_performer_ids
  )
  RETURNING id INTO v_match_id;

  -- 応募手数料はマッチング成立時に初めて徴収する。
  IF v_attempt.fee_due THEN
    SELECT * INTO v_coin_result
    FROM public.spend_coins(
      v_attempt.payer_user_id,
      v_attempt.fee_amount,
      'application_fee',
      CASE WHEN v_application_band_id IS NOT NULL
        THEN 'バンド応募マッチング成立手数料'
        ELSE '演奏案件応募マッチング成立手数料'
      END,
      'application_match_fee:' || v_attempt.id::text,
      p_request_id,
      p_application_id,
      v_match_id
    );

    IF NOT COALESCE(v_coin_result.success, false) THEN
      RAISE EXCEPTION '演奏者のコイン残高が不足しています。コイン不足のためマッチングできません: %',
        COALESCE(v_coin_result.error_message, '残高不足');
    END IF;
  END IF;

  UPDATE public.applications
  SET status = 'accepted'
  WHERE id = p_application_id;

  UPDATE public.application_attempts
  SET status = 'matched', matched_at = now(), match_id = v_match_id,
      fee_charged_at = CASE WHEN fee_due THEN now() ELSE fee_charged_at END,
      updated_at = now()
  WHERE id = v_attempt.id;

  IF v_event THEN

    -- ⑨ 採用後の参加人数合計を再計算
    SELECT COALESCE(SUM(m.participant_count), 0)::bigint
    INTO v_active_count
    FROM public.matches m
    WHERE m.request_id = p_request_id
      AND m.status = 'active'
      AND m.performance_status IS DISTINCT FROM 'cancelled';

    IF v_max_participants IS NOT NULL
       AND v_active_count >= v_max_participants THEN
      UPDATE public.performance_requests
      SET status = 'matched'
      WHERE id = p_request_id;
    END IF;

    SELECT NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.request_id = p_request_id
        AND ct.idempotency_key =
          'event_match_fee:' || p_request_id::text
    )
    INTO v_first_event_match;

    IF v_first_event_match THEN
      SELECT *
      INTO v_coin_result
      FROM public.spend_coins(
        p_facility_user_id,
        v_required_match_fee,
        'match_fee',
        'イベント・レンタル初回マッチング成立手数料',
        'event_match_fee:' || p_request_id::text,
        p_request_id,
        p_application_id,
        v_match_id
      );

      IF NOT COALESCE(v_coin_result.success, false) THEN
        RAISE EXCEPTION '施設のコイン残高が不足しています。コイン不足のためマッチングできません: %',
          COALESCE(v_coin_result.error_message, '残高不足');
      END IF;
    END IF;

  ELSE

    -- 通常案件：自動却下する直接依頼の手数料を返金
    FOR v_invite IN
      SELECT a.id, a.request_id, a.performer_id
      FROM public.applications a
      WHERE a.request_id = p_request_id
        AND a.status = 'pending'
        AND a.id <> p_application_id
        AND a.source = 'facility_invite'
      ORDER BY a.id
      FOR UPDATE OF a
    LOOP

      SELECT ct.user_id, ct.amount
      INTO v_original_fee
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key =
        'direct_invite_fee:' ||
        v_invite.request_id::text || ':' ||
        v_invite.performer_id::text
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
        AND ct.request_id = v_invite.request_id
        AND ct.application_id = v_invite.id;

      IF NOT FOUND THEN
        CONTINUE;
      END IF;

      v_refund_key :=
        'direct_invite_refund:' || v_invite.id::text;

      PERFORM pg_advisory_xact_lock(
        hashtextextended(v_refund_key, 0)
      );

      IF EXISTS (
        SELECT 1
        FROM public.coin_transactions ct
        WHERE ct.idempotency_key = v_refund_key
      ) THEN
        CONTINUE;
      END IF;

      v_refund_amount := -v_original_fee.amount;

      SELECT u.coin_balance
      INTO v_refund_balance
      FROM public.users u
      WHERE u.id = v_original_fee.user_id
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION
          '直接依頼の返金先ユーザーが見つかりません。応募ID: %',
          v_invite.id;
      END IF;

      UPDATE public.users
      SET coin_balance = coin_balance + v_refund_amount
      WHERE id = v_original_fee.user_id
      RETURNING coin_balance INTO v_refund_balance;

      INSERT INTO public.coin_transactions (
        user_id,
        amount,
        transaction_type,
        description,
        balance_after,
        request_id,
        application_id,
        match_id,
        created_by_user_id,
        idempotency_key
      )
      VALUES (
        v_original_fee.user_id,
        v_refund_amount,
        'admin_adjustment',
        '直接依頼の自動却下による手数料返金',
        v_refund_balance,
        v_invite.request_id,
        v_invite.id,
        NULL,
        v_original_fee.user_id,
        v_refund_key
      );

    END LOOP;

    -- 他の応募を却下し、募集終了
    UPDATE public.applications
    SET status = 'rejected'
    WHERE request_id = p_request_id
      AND status = 'pending'
      AND id <> p_application_id;

    UPDATE public.performance_requests
    SET status = 'matched'
    WHERE id = p_request_id;

    v_idempotency_key :=
      'match_fee_attempt:' || v_attempt.id::text;

    SELECT *
    INTO v_coin_result
    FROM public.spend_coins(
      p_facility_user_id,
      v_required_match_fee,
      'match_fee',
      'マッチング成立手数料',
      v_idempotency_key,
      p_request_id,
      p_application_id,
      v_match_id
    );

    IF NOT COALESCE(v_coin_result.success, false) THEN
      RAISE EXCEPTION '施設のコイン残高が不足しています。コイン不足のためマッチングできません: %',
        COALESCE(v_coin_result.error_message, '残高不足');
    END IF;

  END IF;

  SELECT u.coin_balance
  INTO v_facility_balance
  FROM public.users u
  WHERE u.id = p_facility_user_id;

  RETURN QUERY SELECT
    true,
    v_match_id,
    v_facility_balance,
    NULL::text;

END;
$$;


ALTER FUNCTION "public"."accept_application_with_coins_pre_reward_fee_v48"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."accept_direct_invitation_atomic"("p_application_id" "uuid", "p_performer_id" "uuid") RETURNS TABLE("success" boolean, "match_id" "uuid", "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_result record;
BEGIN
  SELECT * INTO v_result
  FROM public.accept_direct_invitation_atomic_pre_reward_fee_v48(
    p_application_id, p_performer_id
  );
  IF NOT COALESCE(v_result.success, false) THEN
    RETURN QUERY SELECT false, v_result.match_id, v_result.error_message;
    RETURN;
  END IF;

  PERFORM public.charge_event_match_transaction_fee_at_match(v_result.match_id);
  PERFORM public.charge_performance_reward_fee_at_match(v_result.match_id);
  RETURN QUERY SELECT true, v_result.match_id, NULL::text;
END;
$$;


ALTER FUNCTION "public"."accept_direct_invitation_atomic"("p_application_id" "uuid", "p_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."accept_direct_invitation_atomic_pre_reward_fee_v48"("p_application_id" "uuid", "p_performer_id" "uuid") RETURNS TABLE("success" boolean, "match_id" "uuid", "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request_id uuid;
  v_request_status text;
  v_request_type text;
  v_max_participants integer;
  v_facility_user_id uuid;
  v_application_performer_id uuid;
  v_application_source text;
  v_application_status text;
  v_match_id uuid;
  v_updated_count integer;
  v_active_count bigint;
  v_coin_result record;
  v_idempotency_key text;
  v_event boolean;
  v_first_event_match boolean;
  v_attempt public.application_attempts%ROWTYPE;
  v_required_direct_fee integer := 100;
  v_required_match_fee integer := 100;
  v_balance_after integer;
BEGIN
    PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT
    pr.id,
    pr.status,
    pr.request_type,
    pr.max_participants,
    f.user_id
  INTO
    v_request_id,
    v_request_status,
    v_request_type,
    v_max_participants,
    v_facility_user_id
  FROM public.applications a
  JOIN public.performance_requests pr
    ON pr.id = a.request_id
  JOIN public.facilities f
    ON f.id = pr.facility_id
  WHERE a.id = p_application_id
  FOR UPDATE OF pr;

  IF NOT FOUND OR v_facility_user_id IS NULL THEN
    RETURN QUERY SELECT
      false, NULL::uuid,
      '案件または施設情報が見つかりません'::text;
    RETURN;
  END IF;

  v_event := v_request_type IN (
    'live', 'festival', 'session', 'rental'
  );

  -- 募集状態を確認
  IF v_event THEN
    IF v_request_status NOT IN ('open', 'matched') THEN
      RETURN QUERY SELECT
        false, NULL::uuid,
        'この募集は終了しています'::text;
      RETURN;
    END IF;
  ELSE
    IF v_request_status <> 'open' THEN
      RETURN QUERY SELECT
        false, NULL::uuid,
        'この募集は終了しています'::text;
      RETURN;
    END IF;
  END IF;

  -- 直接依頼の対象者・状態を確認
  SELECT
    a.performer_id,
    a.source,
    a.status
  INTO
    v_application_performer_id,
    v_application_source,
    v_application_status
  FROM public.applications a
  WHERE a.id = p_application_id
    AND a.request_id = v_request_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_application_performer_id <> p_performer_id THEN
    RETURN QUERY SELECT
      false, NULL::uuid,
      '依頼が見つかりません'::text;
    RETURN;
  END IF;

  IF v_application_source <> 'facility_invite' THEN
    RETURN QUERY SELECT
      false, NULL::uuid,
      '直接依頼ではありません'::text;
    RETURN;
  END IF;

  IF v_application_status <> 'pending' THEN
    RETURN QUERY SELECT
      false, NULL::uuid,
      'この依頼はすでに処理されています'::text;
    RETURN;
  END IF;

  SELECT * INTO v_attempt
  FROM public.application_attempts aa
  WHERE aa.application_id = p_application_id
    AND aa.status = 'pending'
  ORDER BY aa.started_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN QUERY SELECT false, NULL::uuid,
      '応募試行情報が見つかりません。運営にお問い合わせください'::text;
    RETURN;
  END IF;

  IF v_attempt.expires_at <= now() THEN
    UPDATE public.application_attempts
    SET status = 'expired', updated_at = now()
    WHERE id = v_attempt.id;
    UPDATE public.applications SET status = 'rejected'
    WHERE id = p_application_id AND status = 'pending';
    RETURN QUERY SELECT false, NULL::uuid,
      '応募期限の7日間が経過しています'::text;
    RETURN;
  END IF;

  IF v_attempt.source <> 'facility_invite'
     OR v_attempt.fee_type <> 'direct_invite_fee'
     OR v_attempt.fee_amount < 1 OR v_attempt.fee_amount > 1000000
     OR v_attempt.payer_user_id IS DISTINCT FROM v_facility_user_id THEN
    RETURN QUERY SELECT false, NULL::uuid,
      '直接依頼の課金情報が一致しません'::text;
    RETURN;
  END IF;

  SELECT COALESCE(s.direct_invitation_fee_coins, 100),
         COALESCE(s.match_fee_coins, 100)
  INTO v_required_direct_fee, v_required_match_fee
  FROM public.coin_rate_settings s
  WHERE s.id = 1;

  IF v_required_direct_fee < 1 OR v_required_direct_fee > 1000000
     OR v_required_match_fee < 1 OR v_required_match_fee > 1000000 THEN
    RETURN QUERY SELECT false, NULL::uuid, '手数料設定が不正です'::text;
    RETURN;
  END IF;

  -- 同じ演奏者の有効なマッチングを防止
  IF EXISTS (
    SELECT 1
    FROM public.matches m
    WHERE m.request_id = v_request_id
      AND m.performer_id = p_performer_id
      AND m.status = 'active'
  ) THEN
    RETURN QUERY SELECT
      false, NULL::uuid,
      'この演奏者はすでにマッチング済みです'::text;
    RETURN;
  END IF;

  -- イベント・レンタルは定員を確認
  IF v_event THEN
    SELECT COALESCE(SUM(m.participant_count), 0)::bigint
    INTO v_active_count
    FROM public.matches m
    WHERE m.request_id = v_request_id
      AND m.status = 'active'
      AND m.performance_status IS DISTINCT FROM 'cancelled';

    IF v_max_participants IS NOT NULL
       AND v_active_count >= v_max_participants THEN
      UPDATE public.performance_requests
      SET status = 'matched'
      WHERE id = v_request_id;

      RETURN QUERY SELECT
        false, NULL::uuid,
        '募集定員に達しています'::text;
      RETURN;
    END IF;

    IF v_max_participants IS NOT NULL
       AND v_active_count + 1 > v_max_participants THEN
      RETURN QUERY SELECT false, NULL::uuid,
        '募集定員を超えるため承諾できません'::text;
      RETURN;
    END IF;
  ELSE
    -- 通常案件は1人のみ
    IF EXISTS (
      SELECT 1
      FROM public.matches m
      WHERE m.request_id = v_request_id
        AND m.status = 'active'
    ) THEN
      RETURN QUERY SELECT
        false, NULL::uuid,
        'この案件はすでにマッチング済みです'::text;
      RETURN;
    END IF;
  END IF;

  -- 新規マッチングを作成
  -- application_id に承諾した直接依頼のIDを保存する
  INSERT INTO public.matches (
    request_id,
    application_id,
    performer_id,
    status,
    completion_fee_eligible
  )
  VALUES (
    v_request_id,
    p_application_id,
    p_performer_id,
    'active',
    true
  )
  RETURNING id INTO v_match_id;

  -- 直接依頼料金とマッチング成立料金は、成立処理内でのみ徴収する。
  -- 先行する料金徴収が成功しても後続料金が不足すれば、この例外で全体をrollbackする。
  BEGIN
    IF v_attempt.fee_due THEN
      SELECT * INTO v_coin_result
      FROM public.spend_coins(
        v_facility_user_id,
        v_attempt.fee_amount,
        'direct_invite_fee',
        '直接依頼マッチング成立手数料',
        'direct_invite_match_fee:' || v_attempt.id::text,
        v_request_id,
        p_application_id,
        v_match_id
      );
      IF NOT COALESCE(v_coin_result.success, false) THEN
        RAISE EXCEPTION '施設のコイン残高が不足しています。コイン不足のためマッチングできません: %',
          COALESCE(v_coin_result.error_message, '残高不足');
      END IF;
    END IF;
  END;

  UPDATE public.applications
  SET status = 'accepted'
  WHERE id = p_application_id
    AND status = 'pending';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  IF v_updated_count <> 1 THEN
    RAISE EXCEPTION
      '承諾した依頼の状態を更新できませんでした';
  END IF;

  UPDATE public.application_attempts
  SET status = 'matched', matched_at = now(), match_id = v_match_id,
      fee_charged_at = CASE WHEN fee_due THEN now() ELSE fee_charged_at END,
      updated_at = now()
  WHERE id = v_attempt.id;

  IF v_event THEN
    -- イベントは定員到達時のみ募集を終了
    SELECT COALESCE(SUM(m.participant_count), 0)::bigint
    INTO v_active_count
    FROM public.matches m
    WHERE m.request_id = v_request_id
      AND m.status = 'active'
      AND m.performance_status IS DISTINCT FROM 'cancelled';

    IF v_max_participants IS NOT NULL
       AND v_active_count >= v_max_participants THEN
      UPDATE public.performance_requests
      SET status = 'matched'
      WHERE id = v_request_id;
    END IF;

    -- 初回成立料100コインは案件につき1回
    v_idempotency_key :=
      'event_match_fee:' || v_request_id::text;

    SELECT NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_idempotency_key
    )
    INTO v_first_event_match;

    IF v_first_event_match THEN
      SELECT *
      INTO v_coin_result
      FROM public.spend_coins(
        v_facility_user_id,
        v_required_match_fee,
        'match_fee',
        'イベント・レンタル初回マッチング成立手数料',
        v_idempotency_key,
        v_request_id,
        p_application_id,
        v_match_id
      );

      IF NOT COALESCE(v_coin_result.success, false) THEN
        RAISE EXCEPTION '施設のコイン残高が不足しています。コイン不足のためマッチングできません: %',
          COALESCE(v_coin_result.error_message, '残高不足');
      END IF;
    END IF;

    -- 参加費・レンタル料の1%は
    -- 演奏完了時に徴収するため、ここでは徴収しない。

  ELSE
    -- 通常案件：他の応募・依頼を却下して募集終了
    UPDATE public.applications
    SET status = 'rejected'
    WHERE request_id = v_request_id
      AND status = 'pending'
      AND id <> p_application_id;

    UPDATE public.application_attempts aa
    SET status = 'rejected', updated_at = now()
    WHERE aa.request_id = v_request_id
      AND aa.status = 'pending'
      AND aa.application_id <> p_application_id;

    UPDATE public.performance_requests
    SET status = 'matched'
    WHERE id = v_request_id
      AND status = 'open';

    GET DIAGNOSTICS v_updated_count = ROW_COUNT;

    IF v_updated_count <> 1 THEN
      RAISE EXCEPTION
        '案件の状態をmatchedに更新できませんでした';
    END IF;

    -- 通常案件の成立手数料100コインは維持
    v_idempotency_key :=
      'match_fee_attempt:' || v_attempt.id::text;

    SELECT *
    INTO v_coin_result
    FROM public.spend_coins(
      v_facility_user_id,
      v_required_match_fee,
      'match_fee',
      'マッチング成立手数料',
      v_idempotency_key,
      v_request_id,
      p_application_id,
      v_match_id
    );

    IF NOT COALESCE(v_coin_result.success, false) THEN
      RAISE EXCEPTION '施設のコイン残高が不足しています。コイン不足のためマッチングできません: %',
        COALESCE(v_coin_result.error_message, '残高不足');
    END IF;

    -- 施設負担の謝礼1%は演奏完了時に徴収する。
  END IF;

  SELECT u.coin_balance INTO v_balance_after
  FROM public.users u WHERE u.id = v_facility_user_id;

  RETURN QUERY SELECT
    true,
    v_match_id,
    NULL::text;
END;
$$;


ALTER FUNCTION "public"."accept_direct_invitation_atomic_pre_reward_fee_v48"("p_application_id" "uuid", "p_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."acquire_global_mutation_gate_trigger"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  RETURN NULL;
END;
$$;


ALTER FUNCTION "public"."acquire_global_mutation_gate_trigger"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_grant_coins"("p_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_created_by_user_id" "uuid", "p_idempotency_key" "text") RETURNS TABLE("success" boolean, "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_current_balance integer;
  v_new_balance bigint;
  v_existing public.coin_transactions%ROWTYPE;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 入力値の検証
  IF p_user_id IS NULL
     OR p_amount IS NULL
     OR p_amount <= 0
     OR p_description IS NULL
     OR btrim(p_description) = ''
     OR p_created_by_user_id IS NULL
     OR p_idempotency_key IS NULL
     OR btrim(p_idempotency_key) = '' THEN
    RETURN QUERY SELECT
      false, NULL::integer,
      '付与内容が正しくありません'::text;
    RETURN;
  END IF;

  -- 二重実行を防ぐためのロック
  PERFORM pg_advisory_xact_lock(
    hashtextextended(p_idempotency_key, 0)
  );

  -- 同じキーの取引がすでに存在する場合
  SELECT ct.*
  INTO v_existing
  FROM public.coin_transactions ct
  WHERE ct.idempotency_key = p_idempotency_key
  LIMIT 1;

  IF FOUND THEN
    IF v_existing.user_id IS DISTINCT FROM p_user_id
       OR v_existing.amount IS DISTINCT FROM p_amount
       OR v_existing.transaction_type IS DISTINCT FROM 'admin_adjustment'
       OR v_existing.description IS DISTINCT FROM p_description
       OR v_existing.created_by_user_id
            IS DISTINCT FROM p_created_by_user_id THEN
      RETURN QUERY SELECT
        false, NULL::integer,
        '冪等キーが別の取引に使用されています'::text;
      RETURN;
    END IF;

    RETURN QUERY SELECT
      true, v_existing.balance_after, NULL::text;
    RETURN;
  END IF;

  -- 付与先ユーザーをロックして残高を取得
  SELECT u.coin_balance
  INTO v_current_balance
  FROM public.users u
  WHERE u.id = p_user_id
  FOR UPDATE;

  IF NOT FOUND OR v_current_balance IS NULL THEN
    RETURN QUERY SELECT
      false, NULL::integer,
      '付与先ユーザーが見つからないか、残高がありません'::text;
    RETURN;
  END IF;

  -- 管理者のユーザーレコードを確認
  PERFORM 1
  FROM public.users u
  WHERE u.id = p_created_by_user_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, v_current_balance,
      '管理者ユーザーが見つかりません'::text;
    RETURN;
  END IF;

  -- integer の上限を超えないか確認
  v_new_balance := v_current_balance::bigint + p_amount::bigint;

  IF v_new_balance > 2147483647 THEN
    RETURN QUERY SELECT
      false, v_current_balance,
      '付与後の残高が上限を超えます'::text;
    RETURN;
  END IF;

  -- 残高を更新
  UPDATE public.users
  SET coin_balance = v_new_balance::integer
  WHERE id = p_user_id;

  -- 付与履歴を記録
  INSERT INTO public.coin_transactions (
    user_id,
    amount,
    transaction_type,
    description,
    balance_after,
    created_by_user_id,
    idempotency_key
  )
  VALUES (
    p_user_id,
    p_amount,
    'admin_adjustment',
    p_description,
    v_new_balance::integer,
    p_created_by_user_id,
    p_idempotency_key
  );

  RETURN QUERY SELECT
    true, v_new_balance::integer, NULL::text;
END;
$$;


ALTER FUNCTION "public"."admin_grant_coins"("p_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_created_by_user_id" "uuid", "p_idempotency_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."agree_completion_dispute"("p_match_id" "uuid", "p_side" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  m public.matches%ROWTYPE;
  v_case_id uuid;
  agreed_at timestamptz := now();
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_side NOT IN ('facility', 'performer') THEN
    RAISE EXCEPTION 'invalid_side';
  END IF;

  -- 同じマッチングへの同意処理を直列化
  SELECT *
    INTO m
    FROM public.matches
   WHERE id = p_match_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'match_not_found';
  END IF;

  IF m.status <> 'active'
     OR m.performance_status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'match_not_active';
  END IF;

  IF m.completion_disputed_at IS NULL THEN
    RAISE EXCEPTION 'no_active_dispute';
  END IF;

  -- 同意日時を記録。再送時は既存日時を維持
  UPDATE public.matches
     SET completion_dispute_facility_agreed_at =
           CASE
             WHEN p_side = 'facility'
             THEN COALESCE(completion_dispute_facility_agreed_at, agreed_at)
             ELSE completion_dispute_facility_agreed_at
           END,
         completion_dispute_performer_agreed_at =
           CASE
             WHEN p_side = 'performer'
             THEN COALESCE(completion_dispute_performer_agreed_at, agreed_at)
             ELSE completion_dispute_performer_agreed_at
           END
   WHERE id = p_match_id
   RETURNING * INTO m;

  -- 双方の同意がそろった場合
  IF m.completion_dispute_facility_agreed_at IS NOT NULL
     AND m.completion_dispute_performer_agreed_at IS NOT NULL THEN

    -- 従来の双方合意履歴を保存
    INSERT INTO public.completion_dispute_history (
      match_id,
      completion_disputed_at,
      completion_disputed_by,
      completion_dispute_reason,
      facility_agreed_at,
      performer_agreed_at,
      resolved_at
    )
    VALUES (
      m.id,
      m.completion_disputed_at,
      COALESCE(m.completion_disputed_by, 'unknown'),
      COALESCE(m.completion_dispute_reason, '理由の記録はありません'),
      m.completion_dispute_facility_agreed_at,
      m.completion_dispute_performer_agreed_at,
      agreed_at
    );

    -- 管理者対応案件も双方合意で解決済みにする
    UPDATE public.completion_dispute_admin_cases
       SET status = 'resolved',
           resolution_source = 'bilateral_agreement',
           resolved_at = agreed_at,
           resolved_by_line_user_id = NULL,
           resolution_note = '双方の合意により解決しました。',
           updated_at = agreed_at
     WHERE match_id = p_match_id
       AND status = 'in_progress'
    RETURNING id INTO v_case_id;

    -- 対応履歴にシステムによる解決を記録
    IF v_case_id IS NOT NULL THEN
      INSERT INTO public.completion_dispute_admin_actions (
        case_id,
        admin_line_user_id,
        action_type,
        note
      )
      VALUES (
        v_case_id,
        'system',
        'resolved',
        '双方の合意により異議申し立てが解決されました。'
      );
    END IF;

    -- matchesの異議申し立て情報を解除
    UPDATE public.matches
       SET completion_disputed_at = NULL,
           completion_disputed_by = NULL,
           completion_dispute_reason = NULL,
           completion_dispute_facility_agreed_at = NULL,
           completion_dispute_performer_agreed_at = NULL
     WHERE id = p_match_id;

    RETURN jsonb_build_object(
      'success', true,
      'resolved', true,
      'message', '双方の合意により異議申し立てを解除しました'
    );
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'resolved', false,
    'message', '同意を記録しました。相手側の同意を待っています'
  );
END;
$$;


ALTER FUNCTION "public"."agree_completion_dispute"("p_match_id" "uuid", "p_side" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_application_attempt_snapshot_to_match"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_attempt public.application_attempts%ROWTYPE;
  v_overlap boolean;
BEGIN
  SELECT aa.* INTO v_attempt
  FROM public.application_attempts aa
  WHERE aa.application_id = NEW.application_id
    AND aa.request_id = NEW.request_id
    AND aa.status = 'pending'
  ORDER BY aa.started_at DESC, aa.id DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND OR v_attempt.participant_snapshot_available IS DISTINCT FROM true
     OR COALESCE(cardinality(v_attempt.participant_performer_ids), 0) < 1 THEN
    RAISE EXCEPTION '応募時の参加者スナップショットがないためマッチングを成立できません';
  END IF;
  IF v_attempt.performer_id IS DISTINCT FROM NEW.performer_id
     OR v_attempt.band_id IS DISTINCT FROM NEW.band_id THEN
    RAISE EXCEPTION '応募試行とマッチング対象が一致しません';
  END IF;
  IF NEW.band_id IS NOT NULL AND v_attempt.band_snapshot_available IS DISTINCT FROM true THEN
    RAISE EXCEPTION '応募時のバンド情報がないためマッチングを成立できません';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.matches existing
    JOIN unnest(v_attempt.participant_performer_ids) AS participant(performer_id)
      ON participant.performer_id = ANY(CASE WHEN COALESCE(cardinality(existing.participant_performer_ids), 0) > 0 THEN existing.participant_performer_ids ELSE ARRAY[existing.performer_id]::uuid[] END)
    WHERE existing.request_id = NEW.request_id
      AND existing.status = 'active'
  ) INTO v_overlap;
  IF v_overlap THEN
    RAISE EXCEPTION 'この案件では参加者の重複マッチングはできません';
  END IF;

  NEW.participant_performer_ids := v_attempt.participant_performer_ids;
  NEW.participant_count := cardinality(v_attempt.participant_performer_ids);
  NEW.participant_snapshot_available := true;
  NEW.band_name_snapshot := v_attempt.band_name_snapshot;
  NEW.band_description_snapshot := v_attempt.band_description_snapshot;
  NEW.band_leader_performer_id_snapshot := v_attempt.band_leader_performer_id_snapshot;
  NEW.band_snapshot_available := v_attempt.band_snapshot_available;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."apply_application_attempt_snapshot_to_match"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_to_lesson_offer"("p_lesson_offer_id" "uuid", "p_applicant_performer_id" "uuid", "p_message" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_teacher_performer_id uuid;
  v_teacher_user_id uuid;
  v_lesson_fee integer;
  v_capacity integer;
  v_offer_status text;
  v_matched_count integer;
  v_application_id uuid;
  v_balance integer;
  v_new_balance integer;
  v_charge integer;
  v_fee_rate numeric(5,2);
  v_yen_per_coin numeric(12,4);
  v_fee_yen bigint;
  v_tx_id uuid;
  v_teacher_status text;
  v_applicant_status text;
  v_applicant_user_id uuid;
  v_applicant_level text;
  v_target_levels text[];
  v_lesson_date date;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  SELECT lo.performer_id, p.user_id, lo.lesson_fee, lo.capacity, lo.status,
         lo.target_levels, lo.lesson_date
  INTO v_teacher_performer_id, v_teacher_user_id, v_lesson_fee, v_capacity,
       v_offer_status, v_target_levels, v_lesson_date
  FROM public.lesson_offers lo
  JOIN public.performers p ON p.id = lo.performer_id
  WHERE lo.id = p_lesson_offer_id
  FOR UPDATE OF lo;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'レッスン募集が見つかりません');
  END IF;
  IF v_offer_status <> 'open' THEN
    RETURN jsonb_build_object('success', false, 'error', 'このレッスンは募集を終了しています');
  END IF;
  IF v_lesson_date IS NOT NULL
     AND v_lesson_date < (now() AT TIME ZONE 'Asia/Tokyo')::date THEN
    RETURN jsonb_build_object('success', false, 'error', '開催日を過ぎたレッスンには応募できません');
  END IF;
  IF p_applicant_performer_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', '応募する演奏者が見つかりません');
  END IF;
  SELECT p.user_id, p.status_level, u.account_status
  INTO v_applicant_user_id, v_applicant_level, v_applicant_status
  FROM public.performers p
  JOIN public.users u ON u.id = p.user_id
  WHERE p.id = p_applicant_performer_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', '応募する演奏者が見つかりません');
  END IF;
  IF p_applicant_performer_id = v_teacher_performer_id
     OR v_applicant_user_id = v_teacher_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', '自分自身のレッスンには応募できません');
  END IF;
  IF v_applicant_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', '有効なアカウントが必要です');
  END IF;
  IF COALESCE(cardinality(v_target_levels), 0) > 0 AND (
    v_applicant_level IS NULL OR NOT EXISTS (
      SELECT 1
      FROM unnest(v_target_levels) AS target(level)
      WHERE
        CASE lower(btrim(target.level))
          WHEN 'beginner' THEN 'beginner'
          WHEN '初心者' THEN 'beginner'
          WHEN '初級' THEN 'beginner'
          WHEN '初級者' THEN 'beginner'
          WHEN 'amateur' THEN 'amateur'
          WHEN 'アマ' THEN 'amateur'
          WHEN 'アマチュア' THEN 'amateur'
          WHEN 'pro' THEN 'pro'
          WHEN 'プロ' THEN 'pro'
          WHEN 'プロフェッショナル' THEN 'pro'
          ELSE lower(btrim(target.level))
        END
        =
        CASE lower(btrim(v_applicant_level))
          WHEN 'beginner' THEN 'beginner'
          WHEN '初心者' THEN 'beginner'
          WHEN '初級' THEN 'beginner'
          WHEN '初級者' THEN 'beginner'
          WHEN 'amateur' THEN 'amateur'
          WHEN 'アマ' THEN 'amateur'
          WHEN 'アマチュア' THEN 'amateur'
          WHEN 'pro' THEN 'pro'
          WHEN 'プロ' THEN 'pro'
          WHEN 'プロフェッショナル' THEN 'pro'
          ELSE lower(btrim(v_applicant_level))
        END
    )
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', '登録プロフィールの演奏者レベルが募集対象外のため応募できません');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.lesson_applications
    WHERE lesson_offer_id = p_lesson_offer_id
      AND applicant_performer_id = p_applicant_performer_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'このレッスンにはすでに応募しています');
  END IF;

  SELECT COUNT(*)::integer INTO v_matched_count
  FROM public.lesson_applications
  WHERE lesson_offer_id = p_lesson_offer_id AND status = 'matched';

  IF v_matched_count >= v_capacity THEN
    UPDATE public.lesson_offers SET status = 'closed' WHERE id = p_lesson_offer_id;
    RETURN jsonb_build_object('success', false, 'error', 'このレッスンは定員に達しています');
  END IF;

  SELECT COALESCE(s.lesson_match_fee_percent, 10),
         COALESCE(s.coin_purchase_yen_per_coin, 10)
  INTO v_fee_rate, v_yen_per_coin
  FROM public.coin_rate_settings s WHERE s.id = 1;
  IF NOT FOUND OR v_fee_rate < 0 OR v_fee_rate > 100 OR v_yen_per_coin <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'レッスン成立手数料の設定が正しくありません');
  END IF;
  v_fee_yen := CEIL(GREATEST(v_lesson_fee, 0)::numeric * v_fee_rate / 100.0)::bigint;
  v_charge := CEIL(v_fee_yen / v_yen_per_coin)::integer;

  SELECT u.coin_balance, u.account_status
  INTO v_balance, v_teacher_status
  FROM public.users u WHERE u.id = v_teacher_user_id FOR UPDATE;
  IF NOT FOUND OR v_balance IS NULL OR v_teacher_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', '講師アカウントを確認できません');
  END IF;
  IF v_balance < 0 OR v_balance < v_charge THEN
    RETURN jsonb_build_object('success', false, 'error', '講師のコイン残高が不足しているため成立できません');
  END IF;

  INSERT INTO public.lesson_applications (
    lesson_offer_id, applicant_performer_id, message, status, matched_at
  ) VALUES (
    p_lesson_offer_id, p_applicant_performer_id, p_message, 'matched', now()
  ) RETURNING id INTO v_application_id;

  v_new_balance := v_balance - v_charge;
  IF v_charge > 0 THEN
    UPDATE public.users SET coin_balance = v_new_balance WHERE id = v_teacher_user_id;
    INSERT INTO public.coin_transactions (
      user_id, amount, transaction_type, description, balance_after,
      created_by_user_id, idempotency_key
    ) VALUES (
      v_teacher_user_id, -v_charge, 'lesson_match_fee', 'レッスン成立手数料',
      v_new_balance, v_teacher_user_id, 'lesson_match_fee:' || v_application_id::text
    ) RETURNING id INTO v_tx_id;
  ELSE
    v_new_balance := v_balance;
  END IF;

  INSERT INTO public.lesson_fee_snapshots (
    lesson_application_id, lesson_offer_id, payer_user_id, base_amount_yen,
    fee_percent, fee_amount_yen, yen_per_coin, fee_amount_coins,
    coin_transaction_id, charged_at
  ) VALUES (
    v_application_id, p_lesson_offer_id, v_teacher_user_id, v_lesson_fee,
    v_fee_rate, v_fee_yen, v_yen_per_coin, v_charge, v_tx_id,
    CASE WHEN v_charge > 0 THEN now() ELSE NULL END
  );

  UPDATE public.lesson_offers
  SET status = CASE WHEN v_matched_count + 1 >= v_capacity THEN 'closed' ELSE status END
  WHERE id = p_lesson_offer_id;

  RETURN jsonb_build_object(
    'success', true, 'application_id', v_application_id,
    'coins_charged', v_charge, 'balance_after', v_new_balance,
    'lesson_fee', v_lesson_fee, 'message', 'レッスンが成立しました'
  );
END;
$$;


ALTER FUNCTION "public"."apply_to_lesson_offer"("p_lesson_offer_id" "uuid", "p_applicant_performer_id" "uuid", "p_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_to_performance_request"("p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text", "p_attempt_id" "uuid") RETURNS TABLE("success" boolean, "application_id" "uuid", "balance_after" integer, "error_message" "text", "is_reapply" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request public.performance_requests%ROWTYPE;
  v_performer public.performers%ROWTYPE;
  v_existing_id uuid;
  v_existing_status text;
  v_existing_found boolean := false;
  v_application_id uuid;
  v_balance_after integer;
  v_required_fee integer := 10;
  v_error_message text;
  v_is_reapply boolean := false;
BEGIN
    PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_user_id IS NULL
     OR p_request_id IS NULL
     OR p_performer_id IS NULL
     OR p_attempt_id IS NULL THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募情報が正しくありません'::text, false;
    RETURN;
  END IF;

  IF p_message IS NOT NULL
     AND char_length(p_message) > 2000 THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募メッセージは2000文字以内で入力してください'::text,
      false;
    RETURN;
  END IF;

  -- 演奏者とLINEユーザーの紐付けをDB側でも確認
  SELECT *
  INTO v_performer
  FROM public.performers p
  WHERE p.id = p_performer_id
    AND p.user_id = p_user_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募する権限がありません'::text, false;
    RETURN;
  END IF;

  -- 案件をロックして同時応募・募集状態変更を制御
  SELECT *
  INTO v_request
  FROM public.performance_requests pr
  WHERE pr.id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '案件が見つかりません'::text, false;
    RETURN;
  END IF;

  IF v_request.status <> 'open' THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      'この案件は現在応募できません'::text, false;
    RETURN;
  END IF;

  -- 応募期限確認（締切日当日は応募可能）
  IF v_request.application_deadline IS NULL
     OR (now() AT TIME ZONE 'Asia/Tokyo')::date
        > v_request.application_deadline THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      '応募期限を過ぎています'::text, false;
    RETURN;
  END IF;

  -- 募集対象レベル確認
  -- NULLまたは空配列なら制限なし
  IF COALESCE(cardinality(v_request.target_levels), 0) > 0 THEN
    IF v_performer.status_level IS NULL
       OR NOT EXISTS (
         SELECT 1
         FROM unnest(v_request.target_levels) AS target(level)
         WHERE
           CASE lower(btrim(target.level))
             WHEN 'beginner' THEN 'beginner'
             WHEN '初心者' THEN 'beginner'
             WHEN '初級' THEN 'beginner'
             WHEN '初級者' THEN 'beginner'
             WHEN 'amateur' THEN 'amateur'
             WHEN 'アマチュア' THEN 'amateur'
             WHEN 'pro' THEN 'pro'
             WHEN 'プロ' THEN 'pro'
             WHEN 'プロフェッショナル' THEN 'pro'
             ELSE lower(btrim(target.level))
           END
           =
           CASE lower(btrim(v_performer.status_level))
             WHEN 'beginner' THEN 'beginner'
             WHEN '初心者' THEN 'beginner'
             WHEN '初級' THEN 'beginner'
             WHEN '初級者' THEN 'beginner'
             WHEN 'amateur' THEN 'amateur'
             WHEN 'アマチュア' THEN 'amateur'
             WHEN 'pro' THEN 'pro'
             WHEN 'プロ' THEN 'pro'
             WHEN 'プロフェッショナル' THEN 'pro'
             ELSE lower(btrim(v_performer.status_level))
           END
       ) THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        '登録プロフィールの演奏者レベルが募集対象外のため応募できません'::text,
        false;
      RETURN;
    END IF;
  END IF;

  -- 応募時は徴収せず、必要残高だけを確認する。
  SELECT COALESCE(s.application_fee_coins, 10)
  INTO v_required_fee
  FROM public.coin_rate_settings s
  WHERE s.id = 1;
  IF NOT FOUND THEN v_required_fee := 10; END IF;
  IF v_required_fee < 1 OR v_required_fee > 1000000 THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '応募手数料の設定値が不正です'::text, false;
    RETURN;
  END IF;

  SELECT u.coin_balance
  INTO v_balance_after
  FROM public.users u
  WHERE u.id = p_user_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      'ユーザー情報が見つかりません'::text, false;
    RETURN;
  END IF;

  IF COALESCE(v_balance_after, 0) < v_required_fee THEN
    RETURN QUERY SELECT false, NULL::uuid, v_balance_after,
      'コイン不足のため応募できません'::text, false;
    RETURN;
  END IF;

  -- 個人応募だけを確認（バンド応募は除外）
  SELECT a.id, a.status
  INTO v_existing_id, v_existing_status
  FROM public.applications a
  WHERE a.request_id = p_request_id
    AND a.performer_id = p_performer_id
    AND a.band_id IS NULL
  FOR UPDATE;

  v_existing_found := FOUND;

  IF v_existing_found THEN
    IF v_existing_status = 'pending' AND EXISTS (
      SELECT 1 FROM public.application_attempts aa
      WHERE aa.application_id = v_existing_id
        AND aa.status = 'pending' AND aa.expires_at <= now()
    ) THEN
      UPDATE public.application_attempts
      SET status = 'expired', updated_at = now()
      WHERE application_id = v_existing_id
        AND status = 'pending' AND expires_at <= now();
      UPDATE public.applications SET status = 'rejected'
      WHERE id = v_existing_id AND status = 'pending';
      v_existing_status := 'rejected';
    END IF;

    IF v_existing_status = 'pending' THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この案件にはすでに応募しています'::text, false;
      RETURN;
    END IF;

    IF v_existing_status = 'accepted' THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この案件にはすでに採用されています'::text, false;
      RETURN;
    END IF;

    IF v_existing_status <> 'rejected' THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer,
        'この応募は現在再応募できない状態です'::text, false;
      RETURN;
    END IF;

    v_is_reapply := true;
  END IF;

  -- 応募登録と試行記録を同一トランザクションで作成する。
  BEGIN
    IF v_is_reapply THEN
      UPDATE public.applications
      SET message = NULLIF(p_message, ''), status = 'pending', source = 'performer_apply'
      WHERE id = v_existing_id
      RETURNING id INTO v_application_id;

      UPDATE public.application_attempts
      SET status = 'rejected', updated_at = now()
      WHERE application_id = v_application_id AND status = 'pending';
    ELSE
      INSERT INTO public.applications (
        request_id, performer_id, message, status, source, band_id
      ) VALUES (
        p_request_id, p_performer_id, NULLIF(p_message, ''), 'pending', 'performer_apply', NULL
      ) RETURNING id INTO v_application_id;
    END IF;

    INSERT INTO public.application_attempts (
      id, application_id, request_id, performer_id, band_id, payer_user_id,
      source, fee_type, fee_amount, fee_due, status, started_at, expires_at
    ) VALUES (
      p_attempt_id, v_application_id, p_request_id, p_performer_id, NULL, p_user_id,
      'performer_apply', 'application_fee', v_required_fee, true, 'pending',
      now(), now() + interval '7 days'
    );

  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error_message = MESSAGE_TEXT;
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      v_error_message, v_is_reapply;
    RETURN;
  END;

  RETURN QUERY SELECT
    true,
    v_application_id,
    v_balance_after,
    NULL::text,
    v_is_reapply;
END;
$$;


ALTER FUNCTION "public"."apply_to_performance_request"("p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text", "p_attempt_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_to_performance_request_as_band"("p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") RETURNS TABLE("success" boolean, "application_id" "uuid", "balance_after" integer, "coins_spent" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_band public.bands%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;
  v_application public.applications%ROWTYPE;
  v_existing_transaction public.coin_transactions%ROWTYPE;
  v_attempt_id uuid := gen_random_uuid();
  v_balance integer;
  v_required_coins integer;
  v_attempt_count integer;
  v_idempotency_key text;
  v_spend_success boolean;
  v_spend_balance integer;
  v_spend_error text;
  v_member_count integer;
  v_error_message text;
BEGIN
    PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_user_id IS NULL
     OR p_performer_id IS NULL
     OR p_band_id IS NULL
     OR p_request_id IS NULL THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '応募情報が正しくありません'::text;
    RETURN;
  END IF;

  IF p_message IS NOT NULL AND char_length(p_message) > 2000 THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '応募メッセージは2000文字以内で入力してください'::text;
    RETURN;
  END IF;

  -- 実行者と演奏者の紐付けを確認
  PERFORM 1
  FROM public.performers p
  WHERE p.id = p_performer_id
    AND p.user_id = p_user_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '演奏者情報を確認できません'::text;
    RETURN;
  END IF;

  -- ① 案件行を最初にロック
  SELECT *
  INTO v_request
  FROM public.performance_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '案件が見つかりません'::text;
    RETURN;
  END IF;

  -- ② バンド行をロック
  SELECT *
  INTO v_band
  FROM public.bands
  WHERE id = p_band_id
  FOR UPDATE;

  IF NOT FOUND OR v_band.status <> 'active' THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '活動中のバンドが見つかりません'::text;
    RETURN;
  END IF;

  -- リーダー本人か確認
  PERFORM 1
  FROM public.band_members bm
  WHERE bm.band_id = p_band_id
    AND bm.performer_id = p_performer_id
    AND bm.role = 'leader'
    AND bm.status = 'active';

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      'バンドリーダーだけがバンド名義で応募できます'::text;
    RETURN;
  END IF;

  -- 案件の応募条件確認
  IF v_request.status <> 'open' THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      'この案件は現在応募できません'::text;
    RETURN;
  END IF;

  IF v_request.application_deadline IS NULL
     OR (now() AT TIME ZONE 'Asia/Tokyo')::date
        > v_request.application_deadline THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '応募期限を過ぎています'::text;
    RETURN;
  END IF;

  -- 活動中のメンバー数を確認
  SELECT count(*)::integer
  INTO v_member_count
  FROM public.band_members bm
  WHERE bm.band_id = p_band_id
    AND bm.status = 'active';

  IF v_member_count = 0 THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      'バンドに活動中のメンバーがいません'::text;
    RETURN;
  END IF;

  -- 募集対象レベルを確認
  IF COALESCE(cardinality(v_request.target_levels), 0) > 0 THEN
    IF EXISTS (
      SELECT 1
      FROM public.band_members bm
      JOIN public.performers p
        ON p.id = bm.performer_id
      WHERE bm.band_id = p_band_id
        AND bm.status = 'active'
        AND (
          p.status_level IS NULL
          OR NOT EXISTS (
            SELECT 1
            FROM unnest(v_request.target_levels) AS target(level)
            WHERE
              CASE lower(btrim(target.level))
                WHEN 'beginner' THEN 'beginner'
                WHEN '初心者' THEN 'beginner'
                WHEN '初級' THEN 'beginner'
                WHEN '初級者' THEN 'beginner'
                WHEN 'amateur' THEN 'amateur'
                WHEN 'アマチュア' THEN 'amateur'
                WHEN 'pro' THEN 'pro'
                WHEN 'プロ' THEN 'pro'
                WHEN 'プロフェッショナル' THEN 'pro'
                ELSE lower(btrim(target.level))
              END
              =
              CASE lower(btrim(p.status_level))
                WHEN 'beginner' THEN 'beginner'
                WHEN '初心者' THEN 'beginner'
                WHEN '初級' THEN 'beginner'
                WHEN '初級者' THEN 'beginner'
                WHEN 'amateur' THEN 'amateur'
                WHEN 'アマチュア' THEN 'amateur'
                WHEN 'pro' THEN 'pro'
                WHEN 'プロ' THEN 'pro'
                WHEN 'プロフェッショナル' THEN 'pro'
                ELSE lower(btrim(p.status_level))
              END
          )
        )
    ) THEN
      RETURN QUERY SELECT
        false, NULL::uuid, NULL::integer, 0,
        '活動中のバンドメンバー全員が募集対象レベルに該当する必要があります'::text;
      RETURN;
    END IF;
  END IF;

  -- ③ 既存応募レコードをロック
  SELECT *
  INTO v_application
  FROM public.applications a
  WHERE a.request_id = p_request_id
    AND a.band_id = p_band_id
  FOR UPDATE;

  -- コイン設定を取得
  SELECT COALESCE(s.application_fee_coins, 10)
  INTO v_required_coins
  FROM public.coin_rate_settings s
  WHERE s.id = 1
  FOR SHARE;

  IF NOT FOUND THEN
    v_required_coins := 10;
  END IF;

  IF v_required_coins IS NULL
     OR v_required_coins < 1
     OR v_required_coins > 1000000 THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      '応募手数料の設定値が不正です'::text;
    RETURN;
  END IF;

  -- ④ リーダーのユーザー残高をロック
  SELECT COALESCE(u.coin_balance, 0)
  INTO v_balance
  FROM public.users u
  WHERE u.id = p_user_id
  ;

  IF NOT FOUND THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer, 0,
      'ユーザー情報が見つかりません'::text;
    RETURN;
  END IF;

  -- 既存応募の状態確認。7日経過した試行はここでも期限切れにする。
  IF v_application.id IS NOT NULL THEN
    IF v_application.status = 'pending' AND EXISTS (
      SELECT 1 FROM public.application_attempts aa
      WHERE aa.application_id = v_application.id
        AND aa.status = 'pending' AND aa.expires_at <= now()
    ) THEN
      UPDATE public.application_attempts
      SET status = 'expired', updated_at = now()
      WHERE application_id = v_application.id
        AND status = 'pending' AND expires_at <= now();
      UPDATE public.applications SET status = 'rejected'
      WHERE id = v_application.id AND status = 'pending';
      v_application.status := 'rejected';
    END IF;

    IF v_application.status = 'accepted' THEN
      RETURN QUERY SELECT
        false, v_application.id, v_balance, 0,
        'このバンドはすでにこの案件に採用されています'::text;
      RETURN;
    END IF;

    IF v_application.status = 'pending' THEN
      RETURN QUERY SELECT false, v_application.id, v_balance, 0,
        'このバンドはすでにこの案件に応募しています'::text;
      RETURN;
    END IF;
  END IF;

  -- 新規応募または却下済み応募の再応募。応募時には徴収せず、残高のみ確認。
  IF COALESCE(v_balance, 0) < v_required_coins THEN
    RETURN QUERY SELECT false, NULL::uuid, v_balance, 0,
      'コイン不足のため応募できません'::text;
    RETURN;
  END IF;

  BEGIN
    IF v_application.id IS NOT NULL THEN
      UPDATE public.applications
      SET performer_id = p_performer_id,
          message = NULLIF(btrim(COALESCE(p_message, '')), ''),
          status = 'pending', source = 'band_apply'
      WHERE id = v_application.id
      RETURNING * INTO v_application;

      UPDATE public.application_attempts
      SET status = 'rejected', updated_at = now()
      WHERE application_id = v_application.id AND status = 'pending';
    ELSE
      INSERT INTO public.applications (
        request_id, performer_id, band_id, message, status, source
      ) VALUES (
        p_request_id, p_performer_id, p_band_id,
        NULLIF(btrim(COALESCE(p_message, '')), ''), 'pending', 'band_apply'
      ) RETURNING * INTO v_application;
    END IF;

    INSERT INTO public.application_attempts (
      id, application_id, request_id, performer_id, band_id, payer_user_id,
      source, fee_type, fee_amount, fee_due, status, started_at, expires_at
    ) VALUES (
      v_attempt_id, v_application.id, p_request_id, p_performer_id, p_band_id,
      p_user_id, 'band_apply', 'application_fee', v_required_coins, true,
      'pending', now(), now() + interval '7 days'
    );

    RETURN QUERY SELECT true, v_application.id, v_balance, 0, NULL::text;
    RETURN;

  EXCEPTION WHEN unique_violation THEN
    RETURN QUERY SELECT false, NULL::uuid, v_balance, 0,
      'このバンドはすでにこの案件に応募しています'::text;
    RETURN;
  WHEN OTHERS THEN
    RETURN QUERY SELECT false, NULL::uuid, v_balance, 0,
      '応募登録に失敗しました'::text;
    RETURN;
  END;
END;
$$;


ALTER FUNCTION "public"."apply_to_performance_request_as_band"("p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_event_request_with_refund"("p_request_id" "uuid", "p_facility_id" "uuid") RETURNS "jsonb"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT public.cancel_event_request_with_refund_internal(
    p_request_id,
    p_facility_id,
    false
  );
$$;


ALTER FUNCTION "public"."cancel_event_request_with_refund"("p_request_id" "uuid", "p_facility_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_event_request_with_refund_internal"("p_request_id" "uuid", "p_facility_id" "uuid", "p_allow_closed" boolean DEFAULT false) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request public.performance_requests%ROWTYPE;
  v_facility_user_id uuid;
  v_match public.matches%ROWTYPE;
  v_application public.applications%ROWTYPE;

  v_fee_type text;
  v_fee_refund_key text;
  v_direct_refund_key text;
  v_initial_refund_key text :=
    'event_match_refund:' || p_request_id::text;

  v_balance integer;
  v_refund_amount integer := 0;
  v_fee_refund_amount integer := 0;
  v_direct_refund_amount integer := 0;
  v_direct_fee_amount integer := 0;
  v_attempt_id uuid;
  v_initial_refund_amount integer := 0;
  v_initial_fee_amount integer := 0;
  v_pending_direct_refund integer := 0;
  v_cancelled_count integer := 0;
  v_cancelled_match_ids uuid[] := ARRAY[]::uuid[];
  v_has_initial_fee boolean := false;
  v_has_completed_match boolean := false;

  -- 未承認の直接依頼の通知情報
  v_pending_direct_notifications jsonb := '[]'::jsonb;
  v_pending_direct_line_user_id text;
  v_pending_direct_performer_name text;
  v_facility_name text;
  v_source public.coin_transactions%ROWTYPE;
  v_source_refund jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_request_id IS NULL OR p_facility_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '案件IDまたは施設IDが指定されていません'
    );
  END IF;

  -- 1. 案件を最初にロック
  SELECT *
  INTO v_request
  FROM public.performance_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '案件が見つかりません'
    );
  END IF;

  IF v_request.facility_id IS DISTINCT FROM p_facility_id THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'この案件をキャンセルする権限がありません'
    );
  END IF;

  IF v_request.request_type NOT IN (
    'live', 'festival', 'session', 'rental'
  ) THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'イベント・レンタル案件のみ全体キャンセルできます'
    );
  END IF;

  IF v_request.status = 'closed'
     AND COALESCE(p_allow_closed, false) IS NOT TRUE
  THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'この案件はすでに募集終了しています'
    );
  END IF;

  -- 完了済みマッチングの有無を記録
  SELECT EXISTS (
    SELECT 1
    FROM public.matches m
    WHERE m.request_id = p_request_id
      AND m.status = 'active'
      AND (
        m.performance_status = 'completed'
        OR m.completed_at IS NOT NULL
      )
  )
  INTO v_has_completed_match;

  -- 通常キャンセルでは完了済みがあれば中断
  -- 施設退会時だけ、完了済みを維持して続行
  IF v_has_completed_match
     AND COALESCE(p_allow_closed, false) IS NOT TRUE
  THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '演奏完了済みのマッチングがあるため全体キャンセルできません'
    );
  END IF;

  SELECT f.user_id, f.name
  INTO v_facility_user_id, v_facility_name
  FROM public.facilities f
  WHERE f.id = p_facility_id;

  IF NOT FOUND OR v_facility_user_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '施設ユーザーが見つかりません'
    );
  END IF;

  -- 2. 施設ユーザーの残高行をロック
  SELECT u.coin_balance
  INTO v_balance
  FROM public.users u
  WHERE u.id = v_facility_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '施設ユーザーのコイン情報が見つかりません';
  END IF;

  -- 3. 未完了の対象マッチングだけをID順にロック
  PERFORM 1
  FROM public.matches m
  WHERE m.request_id = p_request_id
    AND m.status = 'active'
    AND m.performance_status IS DISTINCT FROM 'cancelled'
    AND m.performance_status IS DISTINCT FROM 'completed'
    AND m.completed_at IS NULL
  ORDER BY m.id
  FOR UPDATE;

  -- 4. 対象応募をID順にロック
  PERFORM 1
  FROM public.applications a
  WHERE a.request_id = p_request_id
  ORDER BY a.id
  FOR UPDATE;

  -- 5. 未完了マッチングだけ返金・キャンセル
  FOR v_match IN
    SELECT m.*
    FROM public.matches m
    WHERE m.request_id = p_request_id
      AND m.status = 'active'
      AND m.performance_status IS DISTINCT FROM 'cancelled'
      AND m.performance_status IS DISTINCT FROM 'completed'
      AND m.completed_at IS NULL
    ORDER BY m.id
  LOOP
    IF v_request.request_type = 'rental' THEN
      v_fee_type := 'rental_match_fee';
      v_fee_refund_key :=
        'rental_match_refund:' || v_match.id::text;
    ELSE
      v_fee_type := 'event_participation_fee';
      v_fee_refund_key :=
        'event_participation_refund:' || v_match.id::text;
    END IF;

    -- 実際の参加手数料だけ返金
    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_fee_refund_key, 0)
    );

    v_fee_refund_amount := 0;

    IF NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_fee_refund_key
    ) THEN
      SELECT -ct.amount
      INTO v_fee_refund_amount
      FROM public.coin_transactions ct
      WHERE ct.user_id = v_facility_user_id
        AND ct.request_id = p_request_id
        AND ct.match_id = v_match.id
        AND ct.transaction_type = v_fee_type
        AND ct.amount < 0
      ORDER BY ct.created_at
      LIMIT 1;

      IF COALESCE(v_fee_refund_amount, 0) > 0 THEN
        UPDATE public.users
        SET coin_balance =
          COALESCE(coin_balance, 0) + v_fee_refund_amount
        WHERE id = v_facility_user_id
        RETURNING coin_balance INTO v_balance;

        INSERT INTO public.coin_transactions (
          user_id,
          amount,
          transaction_type,
          description,
          balance_after,
          request_id,
          application_id,
          match_id,
          idempotency_key
        )
        VALUES (
          v_facility_user_id,
          v_fee_refund_amount,
          'admin_adjustment',
          CASE
            WHEN v_request.request_type = 'rental'
              THEN 'レンタル案件全体キャンセルによる手数料返金'
            ELSE 'イベント全体キャンセルによる参加手数料返金'
          END,
          v_balance,
          p_request_id,
          v_match.application_id,
          v_match.id,
          v_fee_refund_key
        );

        v_refund_amount :=
          v_refund_amount + v_fee_refund_amount;
      END IF;
    END IF;

    -- 成立済み直接依頼の手数料を確認
    IF v_match.application_id IS NOT NULL THEN
      SELECT a.*
      INTO v_application
      FROM public.applications a
      WHERE a.id = v_match.application_id
        AND a.request_id = p_request_id
        AND a.source = 'facility_invite';

      IF FOUND THEN
        SELECT aa.id INTO v_attempt_id
        FROM public.application_attempts aa
        WHERE aa.match_id = v_match.id
          AND aa.application_id = v_application.id
          AND aa.source = 'facility_invite'
          AND aa.fee_type = 'direct_invite_fee'
        ORDER BY aa.matched_at DESC NULLS LAST, aa.started_at DESC
        LIMIT 1;

        IF v_attempt_id IS NOT NULL THEN
          v_direct_refund_key :=
            'direct_invite_refund_attempt:' || v_attempt_id::text;
        ELSE
          v_direct_refund_key :=
            'direct_invite_refund:' || v_application.id::text;
        END IF;

        PERFORM pg_advisory_xact_lock(
          hashtextextended(v_direct_refund_key, 0)
        );

        v_direct_fee_amount := 0;

        IF NOT EXISTS (
          SELECT 1
          FROM public.coin_transactions ct
          WHERE ct.idempotency_key = v_direct_refund_key
        ) THEN
          IF v_attempt_id IS NOT NULL THEN
            SELECT -ct.amount
            INTO v_direct_fee_amount
            FROM public.coin_transactions ct
            WHERE ct.user_id = v_facility_user_id
              AND ct.request_id = p_request_id
              AND ct.application_id = v_application.id
              AND ct.match_id = v_match.id
              AND ct.transaction_type = 'direct_invite_fee'
              AND ct.amount < 0
            ORDER BY ct.created_at DESC
            LIMIT 1;

            IF NOT FOUND THEN
              v_direct_refund_key := 'direct_invite_refund:' || v_application.id::text;
              SELECT -ct.amount
              INTO v_direct_fee_amount
              FROM public.coin_transactions ct
              WHERE ct.user_id = v_facility_user_id
                AND ct.request_id = p_request_id
                AND ct.application_id = v_application.id
                AND ct.transaction_type = 'direct_invite_fee'
                AND ct.amount < 0
                AND ct.idempotency_key = 'direct_invite_fee:' || p_request_id::text || ':' ||
                  v_application.performer_id::text
              ORDER BY ct.created_at
              LIMIT 1;
            END IF;
          ELSE
            SELECT -ct.amount
            INTO v_direct_fee_amount
            FROM public.coin_transactions ct
            WHERE ct.user_id = v_facility_user_id
              AND ct.request_id = p_request_id
              AND ct.application_id = v_application.id
              AND ct.transaction_type = 'direct_invite_fee'
              AND ct.amount < 0
              AND ct.idempotency_key =
                'direct_invite_fee:' || p_request_id::text || ':' ||
                v_application.performer_id::text
            ORDER BY ct.created_at
            LIMIT 1;
          END IF;

          IF COALESCE(v_direct_fee_amount, 0) > 0 THEN
            UPDATE public.users
            SET coin_balance =
              COALESCE(coin_balance, 0) + v_direct_fee_amount
            WHERE id = v_facility_user_id
            RETURNING coin_balance INTO v_balance;

            INSERT INTO public.coin_transactions (
              user_id,
              amount,
              transaction_type,
              description,
              balance_after,
              request_id,
              application_id,
              match_id,
              idempotency_key
            )
            VALUES (
              v_facility_user_id,
              v_direct_fee_amount,
              'admin_adjustment',
              'イベント全体キャンセルによる直接依頼手数料返金',
              v_balance,
              p_request_id,
              v_application.id,
              v_match.id,
              v_direct_refund_key
            );

            v_refund_amount :=
              v_refund_amount + v_direct_fee_amount;

            v_direct_refund_amount :=
              v_direct_refund_amount + v_direct_fee_amount;
          END IF;
        END IF;
      END IF;
    END IF;

    UPDATE public.matches
    SET
      status = 'cancelled',
      performance_status = 'cancelled'
    WHERE id = v_match.id;

    v_cancelled_match_ids := array_append(v_cancelled_match_ids, v_match.id);

    UPDATE public.applications
    SET status = 'rejected'
    WHERE id = v_match.application_id AND status = 'accepted';

    UPDATE public.application_attempts
    SET status = 'cancelled', updated_at = now()
    WHERE match_id = v_match.id
      AND status = 'matched';

    -- V48 final: link/refund every match-scoped debit to its exact source transaction.
    FOR v_source IN
      SELECT ct.id
      FROM public.coin_transactions ct
      WHERE ct.request_id = p_request_id
        AND ct.match_id = v_match.id
        AND ct.amount < 0
        AND ct.transaction_type IN (
          'match_fee', 'facility_reward_fee', 'direct_invite_fee',
          'event_participation_fee', 'rental_match_fee'
        )
        AND (
          ct.transaction_type IN ('direct_invite_fee','event_participation_fee','rental_match_fee')
          OR ct.idempotency_key LIKE 'event_match_transaction_fee:%'
          OR ct.idempotency_key LIKE 'performance_reward_fee_match:%'
          OR ct.idempotency_key LIKE 'match_fee:%'
        )
      ORDER BY ct.id
    LOOP
      v_source_refund := public.refund_coin_transaction(
        v_source.id, '案件全体キャンセル'
      );
      v_refund_amount := v_refund_amount +
        COALESCE((v_source_refund->>'refundAmount')::integer, 0);
    END LOOP;

    v_cancelled_count := v_cancelled_count + 1;
  END LOOP;

  -- 6. 未承認の直接依頼を返金して却下
  FOR v_application IN
    SELECT a.*
    FROM public.applications a
    WHERE a.request_id = p_request_id
      AND a.source = 'facility_invite'
      AND a.status = 'pending'
    ORDER BY a.id
  LOOP
    v_direct_refund_key :=
      'direct_invite_refund:' || v_application.id::text;

    -- 通知先のLINE IDと演奏者名を取得
    v_pending_direct_line_user_id := NULL;
    v_pending_direct_performer_name := NULL;

    SELECT
      u.line_user_id,
      p.name
    INTO
      v_pending_direct_line_user_id,
      v_pending_direct_performer_name
    FROM public.performers p
    JOIN public.users u
      ON u.id = p.user_id
    WHERE p.id = v_application.performer_id
      AND u.account_status = 'active'
      AND u.line_user_id IS NOT NULL
      AND u.line_user_id NOT LIKE 'withdrawn:%';

    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_direct_refund_key, 0)
    );

    v_direct_fee_amount := 0;

    IF NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_direct_refund_key
    ) THEN
      SELECT -ct.amount
      INTO v_direct_fee_amount
      FROM public.coin_transactions ct
      WHERE ct.user_id = v_facility_user_id
        AND ct.request_id = p_request_id
        AND ct.application_id = v_application.id
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
        AND ct.idempotency_key =
          'direct_invite_fee:' ||
          p_request_id::text || ':' ||
          v_application.performer_id::text
      ORDER BY ct.created_at
      LIMIT 1;

      IF COALESCE(v_direct_fee_amount, 0) > 0 THEN
        UPDATE public.users
        SET coin_balance =
          COALESCE(coin_balance, 0) + v_direct_fee_amount
        WHERE id = v_facility_user_id
        RETURNING coin_balance INTO v_balance;

        INSERT INTO public.coin_transactions (
          user_id,
          amount,
          transaction_type,
          description,
          balance_after,
          request_id,
          application_id,
          idempotency_key
        )
        VALUES (
          v_facility_user_id,
          v_direct_fee_amount,
          'admin_adjustment',
          '案件全体キャンセルによる未承認直接依頼手数料返金',
          v_balance,
          p_request_id,
          v_application.id,
          v_direct_refund_key
        );

        v_refund_amount :=
          v_refund_amount + v_direct_fee_amount;

        v_direct_refund_amount :=
          v_direct_refund_amount + v_direct_fee_amount;

        v_pending_direct_refund :=
          v_pending_direct_refund + v_direct_fee_amount;

      END IF;
    END IF;

    -- 新方式の未徴収依頼も、返金額0として取消通知を送る。
    IF v_pending_direct_line_user_id IS NOT NULL THEN
      v_pending_direct_notifications := v_pending_direct_notifications ||
        jsonb_build_array(jsonb_build_object(
          'lineUserId', v_pending_direct_line_user_id,
          'applicationId', v_application.id,
          'requestId', p_request_id,
          'requestTitle', v_request.title,
          'facilityName', v_facility_name,
          'performerName', v_pending_direct_performer_name,
          'refundAmount', COALESCE(v_direct_fee_amount, 0)
        ));
    END IF;

    UPDATE public.applications
    SET status = 'rejected'
    WHERE id = v_application.id
      AND status = 'pending';

    UPDATE public.application_attempts
    SET status = 'rejected', updated_at = now()
    WHERE application_id = v_application.id AND status = 'pending';
  END LOOP;

  -- 7. 初回成立手数料は完了済みマッチングがない場合だけ返金
  IF NOT v_has_completed_match THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_initial_refund_key, 0)
    );

    SELECT -ct.amount
    INTO v_initial_fee_amount
    FROM public.coin_transactions ct
    WHERE ct.user_id = v_facility_user_id
      AND ct.request_id = p_request_id
      AND ct.transaction_type = 'match_fee'
      AND ct.amount < 0
      AND ct.idempotency_key =
        'event_match_fee:' || p_request_id::text
    ORDER BY ct.created_at
    LIMIT 1;

    v_has_initial_fee :=
      COALESCE(v_initial_fee_amount, 0) > 0;

    IF v_has_initial_fee
       AND NOT EXISTS (
         SELECT 1
         FROM public.coin_transactions ct
         WHERE ct.idempotency_key = v_initial_refund_key
       )
    THEN
      UPDATE public.users
      SET coin_balance =
        COALESCE(coin_balance, 0) + v_initial_fee_amount
      WHERE id = v_facility_user_id
      RETURNING coin_balance INTO v_balance;

      INSERT INTO public.coin_transactions (
        user_id,
        amount,
        transaction_type,
        description,
        balance_after,
        request_id,
        idempotency_key
      )
      VALUES (
        v_facility_user_id,
        v_initial_fee_amount,
        'admin_adjustment',
        'イベント全体キャンセルによる初回マッチング手数料返金',
        v_balance,
        p_request_id,
        v_initial_refund_key
      );

      v_refund_amount :=
        v_refund_amount + v_initial_fee_amount;

      v_initial_refund_amount := v_initial_fee_amount;
    END IF;
  END IF;

  -- Link/refund source debits for pending direct invitations that have no match_id.
  FOR v_source IN
    SELECT ct.id
    FROM public.coin_transactions ct
    WHERE ct.request_id = p_request_id
      AND ct.match_id IS NULL
      AND ct.transaction_type = 'direct_invite_fee'
      AND ct.amount < 0
      AND ct.idempotency_key LIKE 'direct_invite_fee:%'
    ORDER BY ct.id
  LOOP
    v_source_refund := public.refund_coin_transaction(
      v_source.id, '案件全体キャンセル（未成立直接依頼）'
    );
    IF COALESCE((v_source_refund->>'alreadyRefunded')::boolean, false) IS NOT TRUE THEN
      v_refund_amount := v_refund_amount +
        COALESCE((v_source_refund->>'refundAmount')::integer, 0);
    END IF;
  END LOOP;

  -- Link the once-only request fee to its source debit only when the existing policy refunded it.
  IF v_initial_refund_amount > 0 THEN
    SELECT ct.id INTO v_source
    FROM public.coin_transactions ct
    WHERE ct.idempotency_key = 'event_match_fee:' || p_request_id::text
      AND ct.transaction_type = 'match_fee' AND ct.amount < 0
    LIMIT 1;
    IF v_source.id IS NOT NULL THEN
      v_source_refund := public.refund_coin_transaction(
        v_source.id, 'イベント・レンタル案件全体キャンセル（初回料金）'
      );
    END IF;
  END IF;

  -- 8. 残った未処理応募を却下
  UPDATE public.applications
  SET status = 'rejected'
  WHERE request_id = p_request_id
    AND status = 'pending';

  UPDATE public.application_attempts
  SET status = 'rejected', updated_at = now()
  WHERE request_id = p_request_id AND status = 'pending';

  -- 9. 案件を募集終了にする
  UPDATE public.performance_requests
  SET status = 'closed'
  WHERE id = p_request_id;

  SELECT u.coin_balance
  INTO v_balance
  FROM public.users u
  WHERE u.id = v_facility_user_id;

  RETURN jsonb_build_object(
    'success', true,
    'requestId', p_request_id,
    'cancelledMatches', v_cancelled_count,
    'cancelledMatchIds', v_cancelled_match_ids,
    'completedMatchesPreserved', v_has_completed_match,
    'refundAmount', v_refund_amount,
    'initialFeeRefund', v_initial_refund_amount,
    'directInviteRefund', v_direct_refund_amount,
    'pendingDirectInviteRefund', v_pending_direct_refund,
    'pendingDirectInviteNotifications', v_pending_direct_notifications,
    'balanceAfter', v_balance,
    'errorMessage', NULL
  );
END;
$$;


ALTER FUNCTION "public"."cancel_event_request_with_refund_internal"("p_request_id" "uuid", "p_facility_id" "uuid", "p_allow_closed" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_lesson_application_with_refund"("p_lesson_application_id" "uuid", "p_actor_performer_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_app public.lesson_applications%ROWTYPE;
  v_offer public.lesson_offers%ROWTYPE;
  v_teacher_user_id uuid;
  v_applicant_user_id uuid;
  v_source_id uuid;
  v_refund jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_lesson_application_id IS NULL OR p_actor_performer_id IS NULL THEN
    RETURN jsonb_build_object('success',false,'errorMessage','レッスン応募IDまたは操作ユーザーが不正です');
  END IF;
  SELECT * INTO v_app FROM public.lesson_applications
  WHERE id=p_lesson_application_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','レッスン応募が見つかりません'); END IF;
  SELECT * INTO v_offer FROM public.lesson_offers WHERE id=v_app.lesson_offer_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'errorMessage','レッスン募集が見つかりません'); END IF;
  SELECT p.user_id INTO v_teacher_user_id FROM public.performers p WHERE p.id=v_offer.performer_id;
  SELECT p.user_id INTO v_applicant_user_id FROM public.performers p WHERE p.id=v_app.applicant_performer_id;
  IF p_actor_performer_id NOT IN (v_offer.performer_id, v_app.applicant_performer_id) THEN
    RETURN jsonb_build_object('success',false,'errorMessage','このレッスンをキャンセルする権限がありません');
  END IF;
  IF v_app.status='cancelled' THEN
    RETURN jsonb_build_object('success',true,'alreadyCancelled',true,'refundAmount',0);
  END IF;
  IF v_app.status='completed' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','完了済みレッスンはキャンセルできません');
  END IF;
  IF v_app.status IS DISTINCT FROM 'matched' THEN
    RETURN jsonb_build_object('success',false,'errorMessage','成立済みレッスンのみキャンセルできます');
  END IF;
  SELECT s.coin_transaction_id INTO v_source_id
  FROM public.lesson_fee_snapshots s
  WHERE s.lesson_application_id=v_app.id;
  IF v_source_id IS NOT NULL THEN
    v_refund := public.refund_coin_transaction(v_source_id,'レッスン成立後キャンセル');
  ELSE
    v_refund := jsonb_build_object('success',true,'refundAmount',0,'alreadyRefunded',false);
  END IF;
  UPDATE public.lesson_applications SET status='cancelled' WHERE id=v_app.id;
  RETURN jsonb_build_object('success',true,'lessonApplicationId',v_app.id,
    'refundAmount',COALESCE((v_refund->>'refundAmount')::integer,0),
    'balanceAfter',v_refund->'balanceAfter');
END;
$$;


ALTER FUNCTION "public"."cancel_lesson_application_with_refund"("p_lesson_application_id" "uuid", "p_actor_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cancel_match_with_direct_invite_refund"("p_match_id" "uuid", "p_facility_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request_id uuid;
  v_match public.matches%ROWTYPE;
  v_application public.applications%ROWTYPE;

  v_facility_user_id uuid;
  v_request_facility_id uuid;
  v_request_type text;
  v_request_status text;

  v_balance integer;
  v_refund_amount integer := 0;
  v_direct_fee_refund_amount integer := 0;
  v_match_fee_refund_amount integer := 0;
  v_fee_refund_amount integer := 0;
  v_active_count integer;

  v_direct_refund_key text;
  v_match_refund_key text;
  v_fee_refund_key text;

  v_has_direct_application boolean := false;
  v_has_direct_fee boolean := false;
  v_has_match_fee boolean := false;
  v_has_event_fee boolean := false;

  v_match_fee_application_id uuid;
  v_event_fee_type text;
  v_event_fee_description text;
  v_event boolean;
  v_attempt_id uuid;
  v_source public.coin_transactions%ROWTYPE;
  v_source_refund jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 事前に案件IDだけ取得。ここではロックしない
  SELECT m.request_id
  INTO v_request_id
  FROM public.matches m
  WHERE m.id = p_match_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'マッチングが見つかりません'
    );
  END IF;

  -- 1. 案件を最初にロック
  SELECT
    pr.request_type,
    pr.status,
    pr.facility_id
  INTO
    v_request_type,
    v_request_status,
    v_request_facility_id
  FROM public.performance_requests pr
  WHERE pr.id = v_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '案件が見つかりません'
    );
  END IF;

  IF v_request_facility_id IS DISTINCT FROM p_facility_id THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'この案件をキャンセルする権限がありません'
    );
  END IF;

  -- 2. 施設ユーザーを確認
  SELECT f.user_id
  INTO v_facility_user_id
  FROM public.facilities f
  WHERE f.id = p_facility_id;

  IF NOT FOUND OR v_facility_user_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '施設ユーザーが見つかりません'
    );
  END IF;

  -- 3. 施設ユーザー残高をロック
  SELECT u.coin_balance
  INTO v_balance
  FROM public.users u
  WHERE u.id = v_facility_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '施設ユーザーのコイン情報が見つかりません';
  END IF;

  -- 4. マッチングをロック
  SELECT m.*
  INTO v_match
  FROM public.matches m
  WHERE m.id = p_match_id
    AND m.request_id = v_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'マッチングが見つかりません'
    );
  END IF;

  -- ロック取得後に状態を再確認
  IF v_match.status = 'cancelled'
     OR v_match.performance_status = 'cancelled' THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'このマッチングはすでにキャンセルされています'
    );
  END IF;

  IF v_match.performance_status = 'completed'
     OR v_match.completed_at IS NOT NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '演奏完了後のマッチングはキャンセルできません'
    );
  END IF;

  IF v_match.status <> 'active' THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'このマッチングは現在キャンセルできません'
    );
  END IF;

  v_event := v_request_type IN (
    'live', 'festival', 'session', 'rental'
  );

  -- 5. 直接依頼の応募を特定してロック
  v_application := NULL;
  v_has_direct_application := false;

  IF v_match.application_id IS NOT NULL THEN
    SELECT a.*
    INTO v_application
    FROM public.applications a
    WHERE a.id = v_match.application_id
      AND a.request_id = v_request_id
      AND a.source = 'facility_invite'
    FOR UPDATE;

    IF FOUND THEN
      v_has_direct_application := true;
    END IF;
  END IF;

  IF v_has_direct_application THEN
    -- 新方式はattempt_id単位で返金キーを分離し、同じ応募行の再依頼でも
    -- 過去の返金履歴に阻まれないようにする。旧方式は従来キーを維持する。
    SELECT aa.id INTO v_attempt_id
    FROM public.application_attempts aa
    WHERE aa.match_id = v_match.id
      AND aa.application_id = v_application.id
      AND aa.source = 'facility_invite'
      AND aa.fee_type = 'direct_invite_fee'
    ORDER BY aa.matched_at DESC NULLS LAST, aa.started_at DESC
    LIMIT 1;

    IF v_attempt_id IS NOT NULL THEN
      v_direct_refund_key :=
        'direct_invite_refund_attempt:' || v_attempt_id::text;

      SELECT -ct.amount
      INTO v_direct_fee_refund_amount
      FROM public.coin_transactions ct
      WHERE ct.application_id = v_application.id
        AND ct.match_id = v_match.id
        AND ct.request_id = v_request_id
        AND ct.user_id = v_facility_user_id
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
      ORDER BY ct.created_at DESC
      LIMIT 1;

      IF NOT FOUND THEN
        -- 既存方式では依頼作成時に徴収しmatch_idがNULLのため旧キーで照合する。
        v_direct_refund_key := 'direct_invite_refund:' || v_application.id::text;
        SELECT -ct.amount
        INTO v_direct_fee_refund_amount
        FROM public.coin_transactions ct
        WHERE ct.application_id = v_application.id
          AND ct.request_id = v_request_id
          AND ct.user_id = v_facility_user_id
          AND ct.transaction_type = 'direct_invite_fee'
          AND ct.amount < 0
          AND ct.idempotency_key = 'direct_invite_fee:' || v_request_id::text || ':' ||
            v_application.performer_id::text
        ORDER BY ct.created_at
        LIMIT 1;
      END IF;
    ELSE
      v_direct_refund_key :=
        'direct_invite_refund:' || v_application.id::text;

      SELECT -ct.amount
      INTO v_direct_fee_refund_amount
      FROM public.coin_transactions ct
      WHERE ct.application_id = v_application.id
        AND ct.request_id = v_request_id
        AND ct.user_id = v_facility_user_id
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
        AND ct.idempotency_key =
          'direct_invite_fee:' || v_request_id::text || ':' ||
          v_application.performer_id::text
      ORDER BY ct.created_at
      LIMIT 1;
    END IF;

    v_has_direct_fee := COALESCE(v_direct_fee_refund_amount, 0) > 0;
  ELSE
    v_direct_refund_key := NULL;
    v_direct_fee_refund_amount := 0;
    v_has_direct_fee := false;
  END IF;

  -- 6. マッチング成立手数料の実際の引き落とし額
  SELECT
    ct.application_id,
    -ct.amount
  INTO
    v_match_fee_application_id,
    v_match_fee_refund_amount
  FROM public.coin_transactions ct
  WHERE ct.match_id = v_match.id
    AND ct.user_id = v_facility_user_id
    AND ct.transaction_type = 'match_fee'
    AND ct.amount < 0
  ORDER BY ct.created_at
  LIMIT 1;

  IF v_event THEN
    v_match_refund_key := NULL;
    v_has_match_fee := false;

    IF v_request_type = 'rental' THEN
      v_event_fee_type := 'rental_match_fee';
      v_event_fee_description := 'レンタル料手数料の返金';
      v_fee_refund_key :=
        'rental_match_refund:' || v_match.id::text;
    ELSE
      v_event_fee_type := 'event_participation_fee';
      v_event_fee_description := 'イベント参加手数料の返金';
      v_fee_refund_key :=
        'event_participation_refund:' || v_match.id::text;
    END IF;

    SELECT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.match_id = v_match.id
        AND ct.user_id = v_facility_user_id
        AND ct.transaction_type = v_event_fee_type
        AND ct.amount < 0
    )
    INTO v_has_event_fee;
  ELSE
    v_match_refund_key :=
      CASE
        WHEN v_has_direct_application AND v_has_direct_fee
          THEN 'direct_invite_match_refund:' || v_match.id::text
        ELSE 'match_fee_refund:' || v_match.id::text
      END;

    v_has_match_fee :=
      COALESCE(v_match_fee_refund_amount, 0) > 0;

    v_fee_refund_key := NULL;
    v_has_event_fee := false;
  END IF;

  -- 7. 直接依頼の送信手数料を返金
  IF v_has_direct_fee THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_direct_refund_key, 0)
    );

    IF NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_direct_refund_key
    ) THEN
      UPDATE public.users
      SET coin_balance =
        COALESCE(coin_balance, 0) + v_direct_fee_refund_amount
      WHERE id = v_facility_user_id
      RETURNING coin_balance INTO v_balance;

      INSERT INTO public.coin_transactions (
        user_id, amount, transaction_type, description,
        balance_after, request_id, application_id,
        match_id, idempotency_key
      )
      VALUES (
        v_facility_user_id,
        v_direct_fee_refund_amount,
        'admin_adjustment',
        '直接依頼のマッチングキャンセルによる直接依頼手数料返金',
        v_balance,
        v_match.request_id,
        v_application.id,
        v_match.id,
        v_direct_refund_key
      );

      v_refund_amount :=
        v_refund_amount + v_direct_fee_refund_amount;
    END IF;
  END IF;

  -- 8. 通常案件の成立手数料を返金
  IF NOT v_event AND v_has_match_fee THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_match_refund_key, 0)
    );

    IF NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_match_refund_key
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.match_id = v_match.id
        AND ct.amount > 0
        AND ct.transaction_type = 'admin_adjustment'
        AND ct.description LIKE '%成立手数料返金%'
    ) THEN
      UPDATE public.users
      SET coin_balance =
        COALESCE(coin_balance, 0) + v_match_fee_refund_amount
      WHERE id = v_facility_user_id
      RETURNING coin_balance INTO v_balance;

      INSERT INTO public.coin_transactions (
        user_id, amount, transaction_type, description,
        balance_after, request_id, application_id,
        match_id, idempotency_key
      )
      VALUES (
        v_facility_user_id,
        v_match_fee_refund_amount,
        'admin_adjustment',
        'マッチングキャンセルによる成立手数料返金',
        v_balance,
        v_match.request_id,
        CASE
          WHEN v_has_direct_application THEN v_application.id
          ELSE v_match_fee_application_id
        END,
        v_match.id,
        v_match_refund_key
      );

      v_refund_amount :=
        v_refund_amount + v_match_fee_refund_amount;
    END IF;
  END IF;

  -- 9. イベント・レンタルの参加費を返金
  IF v_event AND v_has_event_fee THEN
    PERFORM pg_advisory_xact_lock(
      hashtextextended(v_fee_refund_key, 0)
    );

    IF NOT EXISTS (
      SELECT 1
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_fee_refund_key
    ) THEN
      SELECT -ct.amount
      INTO v_fee_refund_amount
      FROM public.coin_transactions ct
      WHERE ct.match_id = v_match.id
        AND ct.request_id = v_request_id
        AND ct.user_id = v_facility_user_id
        AND ct.transaction_type = v_event_fee_type
        AND ct.amount < 0
      ORDER BY ct.created_at
      LIMIT 1;

      IF COALESCE(v_fee_refund_amount, 0) > 0 THEN
        UPDATE public.users
        SET coin_balance =
          COALESCE(coin_balance, 0) + v_fee_refund_amount
        WHERE id = v_facility_user_id
        RETURNING coin_balance INTO v_balance;

        INSERT INTO public.coin_transactions (
          user_id, amount, transaction_type, description,
          balance_after, request_id, application_id,
          match_id, idempotency_key
        )
        VALUES (
          v_facility_user_id,
          v_fee_refund_amount,
          'admin_adjustment',
          v_event_fee_description,
          v_balance,
          v_match.request_id,
          CASE
            WHEN v_has_direct_application THEN v_application.id
            ELSE v_match.application_id
          END,
          v_match.id,
          v_fee_refund_key
        );

        v_refund_amount :=
          v_refund_amount + v_fee_refund_amount;
      END IF;
    END IF;
  END IF;

  -- V48 final: source-linked refunds for V48 match-time fees and legacy fee writers.
  FOR v_source IN
    SELECT ct.id
    FROM public.coin_transactions ct
    WHERE (ct.match_id = v_match.id
        OR (ct.transaction_type = 'direct_invite_fee'
          AND ct.application_id = v_application.id))
      AND ct.amount < 0
      AND ct.transaction_type IN (
        'match_fee', 'facility_reward_fee', 'direct_invite_fee',
        'event_participation_fee', 'rental_match_fee'
      )
      AND (
        ct.transaction_type IN ('direct_invite_fee','event_participation_fee','rental_match_fee')
        OR ct.idempotency_key LIKE 'event_match_transaction_fee:%'
        OR ct.idempotency_key LIKE 'performance_reward_fee_match:%'
        OR ct.idempotency_key LIKE 'match_fee:%'
      )
    ORDER BY ct.id
  LOOP
    v_source_refund := public.refund_coin_transaction(
      v_source.id, 'マッチング個別キャンセル'
    );
    IF COALESCE((v_source_refund->>'alreadyRefunded')::boolean, false) IS NOT TRUE THEN
      v_refund_amount := v_refund_amount +
        COALESCE((v_source_refund->>'refundAmount')::integer, 0);
    END IF;
  END LOOP;

  -- 10. マッチングをキャンセル
  UPDATE public.matches
  SET status = 'cancelled',
      performance_status = 'cancelled'
  WHERE id = v_match.id;

  -- 個別キャンセル後は応募を却下状態へ戻し、再応募可能にする。
  IF v_match.application_id IS NOT NULL THEN
    UPDATE public.applications
    SET status = 'rejected'
    WHERE id = v_match.application_id
      AND status = 'accepted';

    UPDATE public.application_attempts
    SET status = 'cancelled', updated_at = now()
    WHERE match_id = v_match.id
      AND status = 'matched';
  END IF;

  -- 11. 募集状態を更新
  -- 手動で closed にした募集は再開しない
  IF v_request_status IS DISTINCT FROM 'closed' THEN
    IF v_event THEN
      SELECT COUNT(*)::integer
      INTO v_active_count
      FROM public.matches m
      WHERE m.request_id = v_match.request_id
        AND m.status = 'active'
        AND m.performance_status IS DISTINCT FROM 'cancelled';

      UPDATE public.performance_requests
      SET status = CASE
        WHEN v_active_count > 0 THEN 'matched'
        ELSE 'open'
      END
      WHERE id = v_match.request_id;
    ELSE
      UPDATE public.performance_requests
      SET status = 'open'
      WHERE id = v_match.request_id;
    END IF;
  END IF;

  -- 12. 最新残高
  SELECT u.coin_balance
  INTO v_balance
  FROM public.users u
  WHERE u.id = v_facility_user_id;

  RETURN jsonb_build_object(
    'success', true,
    'matchId', v_match.id,
    'refundAmount', v_refund_amount,
    'balanceAfter', v_balance,
    'errorMessage', NULL
  );
END;
$$;


ALTER FUNCTION "public"."cancel_match_with_direct_invite_refund"("p_match_id" "uuid", "p_facility_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."capture_application_attempt_participant_snapshot"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_band public.bands%ROWTYPE;
  v_ids uuid[];
  v_count integer;
BEGIN
  IF NEW.band_id IS NULL THEN
    NEW.participant_performer_ids := ARRAY[NEW.performer_id]::uuid[];
    NEW.participant_snapshot_available := true;
    NEW.band_snapshot_available := false;
    RETURN NEW;
  END IF;

  SELECT * INTO v_band
  FROM public.bands b
  WHERE b.id = NEW.band_id
  FOR SHARE;
  IF NOT FOUND OR v_band.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION '応募時のバンド情報を確認できません';
  END IF;

  SELECT array_agg(bm.performer_id ORDER BY bm.joined_at NULLS LAST, bm.performer_id),
         count(*)::integer
  INTO v_ids, v_count
  FROM public.band_members bm
  WHERE bm.band_id = NEW.band_id AND bm.status = 'active';

  IF COALESCE(v_count, 0) < 1 OR NOT (NEW.performer_id = ANY(COALESCE(v_ids, ARRAY[]::uuid[]))) THEN
    RAISE EXCEPTION '応募時のバンド参加者またはリーダーを確認できません';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.band_members bm
    LEFT JOIN public.performers p ON p.id = bm.performer_id
    LEFT JOIN public.users u ON u.id = p.user_id
    WHERE bm.band_id = NEW.band_id AND bm.status = 'active'
      AND (p.id IS NULL OR u.id IS NULL OR u.account_status IS DISTINCT FROM 'active')
  ) THEN
    RAISE EXCEPTION 'バンドの活動中メンバー全員に有効なアカウントが必要です';
  END IF;

  NEW.participant_performer_ids := v_ids;
  NEW.participant_snapshot_available := true;
  NEW.band_name_snapshot := v_band.name;
  NEW.band_description_snapshot := v_band.description;
  NEW.band_leader_performer_id_snapshot := NEW.performer_id;
  NEW.band_snapshot_available := true;
  NEW.snapshot_quarantine_reason := NULL;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."capture_application_attempt_participant_snapshot"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."charge_event_match_transaction_fee_at_match"("p_match_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;
  v_payer_user_id uuid;
  v_fee integer;
  v_result record;
  v_key text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '成立したマッチングが見つかりません: %', p_match_id; END IF;
  SELECT * INTO v_request FROM public.performance_requests WHERE id = v_match.request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '対象案件が見つかりません: %', v_match.request_id; END IF;
  IF v_request.request_type NOT IN ('live', 'festival', 'session', 'rental') THEN RETURN; END IF;

  SELECT f.user_id INTO v_payer_user_id
  FROM public.facilities f WHERE f.id = v_request.facility_id;
  SELECT COALESCE(s.match_fee_coins, 100) INTO v_fee
  FROM public.coin_rate_settings s WHERE s.id = 1;
  IF v_payer_user_id IS NULL OR v_fee IS NULL OR v_fee < 1 OR v_fee > 1000000 THEN
    RAISE EXCEPTION 'イベント・レンタルの成立手数料設定または支払者が不正です';
  END IF;

  v_key := 'event_match_transaction_fee:' || v_match.id::text;
  SELECT * INTO v_result FROM public.spend_coins(
    v_payer_user_id, v_fee, 'match_fee',
    'イベント・レンタル成立取引ごとのマッチング手数料',
    v_key, v_match.request_id, v_match.application_id, v_match.id
  );
  IF NOT COALESCE(v_result.success, false) THEN
    RAISE EXCEPTION '施設のマッチング成立手数料が不足しています。成立できません: %',
      COALESCE(v_result.error_message, '残高不足');
  END IF;
END;
$$;


ALTER FUNCTION "public"."charge_event_match_transaction_fee_at_match"("p_match_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."charge_performance_reward_fee_at_match"("p_match_id" "uuid") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;
  v_payer_user_id uuid;
  v_rate numeric(5,2);
  v_yen_per_coin numeric(12,4);
  v_fee_yen bigint;
  v_fee_coins integer;
  v_key text;
  v_charge record;
  v_tx public.coin_transactions%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  SELECT * INTO v_match
  FROM public.matches
  WHERE id = p_match_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION '成立したマッチングが見つかりません: %', p_match_id;
  END IF;

  SELECT * INTO v_request
  FROM public.performance_requests
  WHERE id = v_match.request_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION '対象案件が見つかりません: %', v_match.request_id;
  END IF;

  -- This fee is only for performance-request reward amounts, not event/rental fees.
  IF v_request.request_type <> 'performance' OR COALESCE(v_request.reward, 0) <= 0 THEN
    RETURN;
  END IF;

  SELECT f.user_id INTO v_payer_user_id
  FROM public.facilities f
  WHERE f.id = v_request.facility_id;
  IF v_payer_user_id IS NULL THEN
    RAISE EXCEPTION '報酬手数料の支払者（施設）を特定できません';
  END IF;

  SELECT COALESCE(s.performance_reward_fee_percent, 10),
         COALESCE(s.coin_purchase_yen_per_coin, 10)
  INTO v_rate, v_yen_per_coin
  FROM public.coin_rate_settings s
  WHERE s.id = 1;
  IF NOT FOUND OR v_rate IS NULL OR v_rate < 0 OR v_rate > 100
     OR v_yen_per_coin IS NULL OR v_yen_per_coin <= 0 THEN
    RAISE EXCEPTION '成立時報酬手数料またはコイン換算レートの設定が不正です';
  END IF;

  v_fee_yen := CEIL(GREATEST(v_request.reward, 0)::numeric * v_rate / 100.0)::bigint;
  v_fee_coins := CEIL(v_fee_yen / v_yen_per_coin)::integer;
  v_key := 'performance_reward_fee_match:' || v_match.id::text;

  IF EXISTS (SELECT 1 FROM public.match_fee_snapshots WHERE match_id = v_match.id) THEN
    RETURN;
  END IF;

  IF v_fee_coins > 0 THEN
    SELECT * INTO v_charge
    FROM public.spend_coins(
      v_payer_user_id,
      v_fee_coins,
      'facility_reward_fee',
      '演奏案件の成立時報酬手数料（報酬総額 ' || v_request.reward::text || '円、料率 ' || v_rate::text || '%）',
      v_key,
      v_match.request_id,
      v_match.application_id,
      v_match.id
    );
    IF NOT COALESCE(v_charge.success, false) THEN
      RAISE EXCEPTION '施設の報酬手数料コインが不足しています。マッチングを成立できません: %',
        COALESCE(v_charge.error_message, '残高不足');
    END IF;

    SELECT * INTO v_tx
    FROM public.coin_transactions
    WHERE idempotency_key = v_key;
    IF NOT FOUND THEN
      RAISE EXCEPTION '報酬手数料の取引履歴を確認できません';
    END IF;
  END IF;

  INSERT INTO public.match_fee_snapshots (
    match_id, request_id, application_id, fee_kind, payer_user_id,
    base_amount_yen, fee_percent, fee_amount_yen, yen_per_coin,
    fee_amount_coins, coin_transaction_id, charged_at
  ) VALUES (
    v_match.id, v_match.request_id, v_match.application_id,
    'performance_reward', v_payer_user_id,
    GREATEST(v_request.reward, 0), v_rate, v_fee_yen, v_yen_per_coin,
    v_fee_coins, CASE WHEN v_fee_coins > 0 THEN v_tx.id ELSE NULL END,
    CASE WHEN v_fee_coins > 0 THEN now() ELSE NULL END
  );
END;
$$;


ALTER FUNCTION "public"."charge_performance_reward_fee_at_match"("p_match_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_application_attempt_participants"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_performer_id uuid;
BEGIN
  IF NEW.band_id IS NOT NULL THEN
    INSERT INTO public.application_band_trade_history (
      request_id, band_id, application_id, attempt_id, first_attempted_at
    ) VALUES (
      NEW.request_id, NEW.band_id, NEW.application_id, NEW.id, NEW.started_at
    );
  END IF;

  FOREACH v_performer_id IN ARRAY NEW.participant_performer_ids LOOP
    INSERT INTO public.application_participant_claims (
      request_id, performer_id, application_id, attempt_id, band_id, source, claimed_at
    ) VALUES (
      NEW.request_id, v_performer_id, NEW.application_id, NEW.id,
      NEW.band_id, NEW.source, NEW.started_at
    );
  END LOOP;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."claim_application_attempt_participants"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_line_notification_outbox"("p_limit" integer DEFAULT 50) RETURNS TABLE("id" "uuid", "recipient_line_user_id" "text", "messages" "jsonb", "attempt_count" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 200';
  END IF;

  RETURN QUERY
  WITH picked AS (
    SELECT o.id
    FROM public.line_notification_outbox o
    WHERE (
      (o.status = 'pending' AND o.available_at <= now())
      OR (o.status = 'processing' AND o.locked_at < now() - interval '5 minutes')
    )
    ORDER BY o.available_at, o.created_at
    FOR UPDATE SKIP LOCKED
    LIMIT p_limit
  ), claimed AS (
    UPDATE public.line_notification_outbox o
    SET status = 'processing', locked_at = now(), attempt_count = o.attempt_count + 1
    FROM picked
    WHERE o.id = picked.id
    RETURNING o.id, o.recipient_line_user_id, o.messages, o.attempt_count
  )
  SELECT claimed.id, claimed.recipient_line_user_id,
         claimed.messages, claimed.attempt_count
  FROM claimed;
END;
$$;


ALTER FUNCTION "public"."claim_line_notification_outbox"("p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_stripe_webhook_event"("p_stripe_event_id" "text", "p_event_type" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
                                                                                                                                                                                                                                                                         DECLARE
                                                                                                                                                                                                                                                                           v_event public.stripe_webhook_events%ROWTYPE;
                                                                                                                                                                                                                                                                             v_token uuid;
                                                                                                                                                                                                                                                                             BEGIN
                                                                                                                                                                                                                                                                               IF NULLIF(btrim(COALESCE(p_stripe_event_id, '')), '') IS NULL
                                                                                                                                                                                                                                                                                    OR NULLIF(btrim(COALESCE(p_event_type, '')), '') IS NULL THEN
                                                                                                                                                                                                                                                                                        RETURN jsonb_build_object('claimed', false, 'errorMessage', 'Webhook event identity is invalid');
                                                                                                                                                                                                                                                                                          END IF;

                                                                                                                                                                                                                                                                                            v_token := gen_random_uuid();

                                                                                                                                                                                                                                                                                              INSERT INTO public.stripe_webhook_events (
                                                                                                                                                                                                                                                                                                  stripe_event_id, event_type, processing_status,
                                                                                                                                                                                                                                                                                                      processing_token, processing_started_at, attempt_count
                                                                                                                                                                                                                                                                                                        ) VALUES (
                                                                                                                                                                                                                                                                                                            p_stripe_event_id, p_event_type, 'processing',
                                                                                                                                                                                                                                                                                                                v_token, now(), 1
                                                                                                                                                                                                                                                                                                                  )
                                                                                                                                                                                                                                                                                                                    ON CONFLICT (stripe_event_id) DO NOTHING;

                                                                                                                                                                                                                                                                                                                      IF FOUND THEN
                                                                                                                                                                                                                                                                                                                          RETURN jsonb_build_object('claimed', true, 'processingToken', v_token);
                                                                                                                                                                                                                                                                                                                            END IF;

                                                                                                                                                                                                                                                                                                                              SELECT * INTO v_event
                                                                                                                                                                                                                                                                                                                                FROM public.stripe_webhook_events
                                                                                                                                                                                                                                                                                                                                  WHERE stripe_event_id = p_stripe_event_id
                                                                                                                                                                                                                                                                                                                                    FOR UPDATE;

                                                                                                                                                                                                                                                                                                                                      IF NOT FOUND THEN
                                                                                                                                                                                                                                                                                                                                          RETURN jsonb_build_object('claimed', false, 'errorMessage', 'Webhook event row could not be locked');
                                                                                                                                                                                                                                                                                                                                            END IF;

                                                                                                                                                                                                                                                                                                                                              IF v_event.processing_status IN ('processed','ignored') THEN
                                                                                                                                                                                                                                                                                                                                                  RETURN jsonb_build_object('claimed', false, 'duplicate', true, 'status', v_event.processing_status);
                                                                                                                                                                                                                                                                                                                                                    END IF;

                                                                                                                                                                                                                                                                                                                                                      -- An active lease prevents concurrent delivery from processing the same
                                                                                                                                                                                                                                                                                                                                                        -- event. A stale lease can be reclaimed after five minutes.
                                                                                                                                                                                                                                                                                                                                                          IF v_event.processing_status = 'processing'
                                                                                                                                                                                                                                                                                                                                                               AND v_event.processing_started_at > now() - interval '5 minutes' THEN
                                                                                                                                                                                                                                                                                                                                                                   RETURN jsonb_build_object('claimed', false, 'inProgress', true);
                                                                                                                                                                                                                                                                                                                                                                     END IF;

                                                                                                                                                                                                                                                                                                                                                                       UPDATE public.stripe_webhook_events
                                                                                                                                                                                                                                                                                                                                                                         SET event_type = p_event_type,
                                                                                                                                                                                                                                                                                                                                                                               processing_status = 'processing',
                                                                                                                                                                                                                                                                                                                                                                                     processing_token = v_token,
                                                                                                                                                                                                                                                                                                                                                                                           processing_started_at = now(),
                                                                                                                                                                                                                                                                                                                                                                                                 attempt_count = attempt_count + 1,
                                                                                                                                                                                                                                                                                                                                                                                                       error_message = NULL,
                                                                                                                                                                                                                                                                                                                                                                                                             processed_at = NULL
                                                                                                                                                                                                                                                                                                                                                                                                               WHERE stripe_event_id = p_stripe_event_id;

                                                                                                                                                                                                                                                                                                                                                                                                                 RETURN jsonb_build_object('claimed', true, 'processingToken', v_token);
                                                                                                                                                                                                                                                                                                                                                                                                                 END;
                                                                                                                                                                                                                                                                                                                                                                                                                 $$;


ALTER FUNCTION "public"."claim_stripe_webhook_event"("p_stripe_event_id" "text", "p_event_type" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_line_notification_outbox"("p_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_count integer;
BEGIN
  UPDATE public.line_notification_outbox
  SET status = 'sent', sent_at = now(), locked_at = NULL, last_error = NULL
  WHERE id = p_id AND status = 'processing';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count = 1;
END;
$$;


ALTER FUNCTION "public"."complete_line_notification_outbox"("p_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_match_with_fee"("p_match_id" "uuid", "p_completion_mode" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;

  v_application_id uuid;
  v_application_source text;

  v_payer_user_id uuid;
  v_balance integer;
  v_new_balance integer;

  v_fee_base integer := 0;
  v_fee_amount integer := 0;
  v_fee_type text;
  v_fee_description text;
  v_fee_key text;
  v_completion_fee_percent numeric(5,2);

  v_existing_amount integer;
  v_existing_user_id uuid;
  v_existing_type text;
  v_existing_request_id uuid;
  v_existing_application_id uuid;
  v_existing_match_id uuid;

  v_fee_charged boolean := false;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_completion_mode IS NULL
     OR p_completion_mode NOT IN ('mutual', 'auto') THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '完了処理モードが正しくありません'
    );
  END IF;

  IF p_match_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'マッチングIDが指定されていません'
    );
  END IF;

  SELECT m.*
  INTO v_match
  FROM public.matches m
  WHERE m.id = p_match_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'マッチングが見つかりません'
    );
  END IF;

  IF v_match.performance_status = 'completed'
     OR v_match.completed_at IS NOT NULL THEN
    RETURN jsonb_build_object(
      'success', true,
      'alreadyCompleted', true,
      'feeCharged', false,
      'message', 'このマッチングはすでに完了しています'
    );
  END IF;

  IF v_match.status IS DISTINCT FROM 'active'
     OR v_match.performance_status NOT IN ('scheduled', 'active') THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', 'このマッチングは完了できる状態ではありません'
    );
  END IF;

  IF v_match.completion_disputed_at IS NOT NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '完了について異議申し立て中のため確定できません'
    );
  END IF;

  IF p_completion_mode = 'mutual' THEN
    IF v_match.performer_completion_reported_at IS NULL
       OR v_match.facility_completion_reported_at IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '双方の完了報告がそろっていません'
      );
    END IF;
  ELSE
    IF NOT (
      (
        v_match.performer_completion_reported_at IS NOT NULL
        AND v_match.performer_completion_reported_at
              <= now() - interval '7 days'
        AND v_match.facility_completion_reported_at IS NULL
      )
      OR
      (
        v_match.facility_completion_reported_at IS NOT NULL
        AND v_match.facility_completion_reported_at
              <= now() - interval '7 days'
        AND v_match.performer_completion_reported_at IS NULL
      )
    ) THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '自動完了の条件を満たしていません'
      );
    END IF;
  END IF;

  SELECT pr.*
  INTO v_request
  FROM public.performance_requests pr
  WHERE pr.id = v_match.request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorMessage', '案件が見つかりません'
    );
  END IF;

  -- Performance reward fees are charged at match establishment in V48.004.
  -- Do not charge the legacy completion fee a second time.
  IF EXISTS (
    SELECT 1 FROM public.match_fee_snapshots s
    WHERE s.match_id = v_match.id
      AND s.fee_kind = 'performance_reward'
  ) THEN
    v_match.completion_fee_eligible := false;
  END IF;

  -- V48 event/rental transaction fee is charged at match establishment.
  -- Do not additionally charge the legacy completion fee for the same match.
  IF v_request.request_type IN ('live', 'festival', 'session', 'rental')
     AND EXISTS (
       SELECT 1 FROM public.coin_transactions ct
       WHERE ct.match_id = v_match.id
         AND ct.transaction_type = 'match_fee'
         AND ct.amount < 0
         AND ct.idempotency_key = 'event_match_transaction_fee:' || v_match.id::text
     ) THEN
    v_match.completion_fee_eligible := false;
  END IF;

  IF v_match.completion_fee_eligible THEN
    -- matches.application_id で成立した応募を直接特定する
    -- 応募行は再応募時に再利用されるため、現在のapplications.statusではなく
    -- このマッチングIDに結び付いた成立試行を正として特定する。
    SELECT aa.application_id, aa.source
    INTO v_application_id, v_application_source
    FROM public.application_attempts aa
    WHERE aa.match_id = v_match.id
      AND aa.application_id = v_match.application_id
      AND aa.request_id = v_match.request_id
      AND aa.status = 'matched';

    IF NOT FOUND THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '成立した応募を特定できないため、完了処理を中止しました'
      );
    END IF;

    IF v_request.request_type = 'rental' THEN
      v_fee_type := 'rental_match_fee';
      v_fee_description := 'レンタル料の完了手数料';
      v_fee_base := GREATEST(COALESCE(v_request.rental_fee, 0), 0);

      SELECT f.user_id
      INTO v_payer_user_id
      FROM public.facilities f
      WHERE f.id = v_request.facility_id;

    ELSIF v_request.request_type IN ('live', 'festival', 'session') THEN
      v_fee_type := 'event_participation_fee';
      v_fee_description := 'イベント参加費の完了手数料';
      v_fee_base := GREATEST(
        COALESCE(v_request.participation_fee, 0), 0
      );

      SELECT f.user_id
      INTO v_payer_user_id
      FROM public.facilities f
      WHERE f.id = v_request.facility_id;

    ELSIF v_request.request_type = 'performance' THEN
      v_fee_base := GREATEST(COALESCE(v_request.reward, 0), 0);

      IF v_application_source = 'facility_invite' THEN
        v_fee_type := 'facility_reward_fee';
        v_fee_description := '直接依頼報酬の完了手数料';

        SELECT f.user_id
        INTO v_payer_user_id
        FROM public.facilities f
        WHERE f.id = v_request.facility_id;

      ELSIF v_application_source IN ('performer_apply', 'band_apply') THEN
        v_fee_type := 'performer_reward_fee';

        IF v_application_source = 'band_apply' THEN
          v_fee_description := 'バンド演奏報酬の完了手数料';
        ELSE
          v_fee_description := '演奏報酬の完了手数料';
        END IF;

        SELECT p.user_id
        INTO v_payer_user_id
        FROM public.performers p
        WHERE p.id = v_match.performer_id;

      ELSE
        RETURN jsonb_build_object(
          'success', false,
          'errorMessage', '応募元を判定できないため、完了処理を中止しました'
        );
      END IF;

    ELSE
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '案件種別を判定できないため、完了処理を中止しました'
      );
    END IF;

    IF v_payer_user_id IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '手数料の支払者を特定できません'
      );
    END IF;

    SELECT s.completion_fee_percent
    INTO v_completion_fee_percent
    FROM public.coin_rate_settings s
    WHERE s.id = 1;

    IF NOT FOUND OR v_completion_fee_percent IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorMessage', '演奏完了手数料率の設定が見つかりません'
      );
    END IF;

    v_fee_amount := CEIL(
      v_fee_base * v_completion_fee_percent / 100.0
    )::integer;

    v_fee_description :=
      v_fee_description
      || '（設定率 '
      || trim(to_char(v_completion_fee_percent, 'FM990.00'))
      || '%）';

    IF v_fee_amount > 0 THEN
      v_fee_key := 'completion_fee:' || v_match.id::text;

      PERFORM pg_advisory_xact_lock(
        hashtextextended(v_fee_key, 0)
      );

      SELECT
        ct.amount,
        ct.user_id,
        ct.transaction_type,
        ct.request_id,
        ct.application_id,
        ct.match_id
      INTO
        v_existing_amount,
        v_existing_user_id,
        v_existing_type,
        v_existing_request_id,
        v_existing_application_id,
        v_existing_match_id
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key = v_fee_key;

      IF FOUND THEN
        IF v_existing_amount IS DISTINCT FROM -v_fee_amount
           OR v_existing_user_id IS DISTINCT FROM v_payer_user_id
           OR v_existing_type IS DISTINCT FROM v_fee_type
           OR v_existing_request_id IS DISTINCT FROM v_match.request_id
           OR v_existing_application_id IS DISTINCT FROM v_application_id
           OR v_existing_match_id IS DISTINCT FROM v_match.id THEN
          RETURN jsonb_build_object(
            'success', false,
            'errorMessage', '既存の完了手数料の内容が一致しないため、処理を中止しました'
          );
        END IF;

        v_fee_charged := true;
      ELSE
        SELECT u.coin_balance
        INTO v_balance
        FROM public.users u
        WHERE u.id = v_payer_user_id
        FOR UPDATE;

        IF NOT FOUND THEN
          RETURN jsonb_build_object(
            'success', false,
            'errorMessage', '手数料の支払者が見つかりません'
          );
        END IF;

        -- 残高不足でも完了を妨げない。マイナス残高を許容する。
        v_new_balance := v_balance - v_fee_amount;

        UPDATE public.users
        SET coin_balance = v_new_balance
        WHERE id = v_payer_user_id;

        INSERT INTO public.coin_transactions (
          user_id,
          amount,
          transaction_type,
          description,
          balance_after,
          request_id,
          application_id,
          match_id,
          created_by_user_id,
          idempotency_key
        )
        VALUES (
          v_payer_user_id,
          -v_fee_amount,
          v_fee_type,
          v_fee_description,
          v_new_balance,
          v_match.request_id,
          v_application_id,
          v_match.id,
          v_payer_user_id,
          v_fee_key
        );

        v_fee_charged := true;
      END IF;
    END IF;
  END IF;

  UPDATE public.matches
  SET performance_status = 'completed',
      completed_at = now(),
      completion_method = CASE
        WHEN p_completion_mode = 'auto'
          THEN 'auto_completion'
        ELSE 'mutual_confirmation'
      END
  WHERE id = v_match.id;

  RETURN jsonb_build_object(
    'success', true,
    'matchId', v_match.id,
    'feeEligible', v_match.completion_fee_eligible,
    'feeCharged', v_fee_charged,
    'feeAmount', CASE
      WHEN v_match.completion_fee_eligible THEN v_fee_amount
      ELSE 0
    END,
    'feeType', v_fee_type,
    'message', '演奏完了を確定しました'
  );
END;
$$;


ALTER FUNCTION "public"."complete_match_with_fee"("p_match_id" "uuid", "p_completion_mode" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_stripe_coin_purchase"("p_order_id" "uuid", "p_checkout_session_id" "text", "p_payment_intent_id" "text", "p_paid_amount" integer, "p_currency" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
          DECLARE
            v_order public.payment_orders%ROWTYPE;
              v_balance integer;
                v_new_balance bigint;
                  v_account_status text;
                    v_existing_order_id uuid;
                      v_idempotency_key text;
                        v_has_incident boolean := false;
                        BEGIN
                          -- Global transaction gate: acquired before any row/advisory locks.
                            PERFORM pg_advisory_xact_lock(2147483000, 20261116);

                              IF p_order_id IS NULL
                                   OR NULLIF(p_checkout_session_id, '') IS NULL
                                        OR NULLIF(p_payment_intent_id, '') IS NULL
                                             OR p_paid_amount IS NULL OR p_paid_amount <= 0
                                                  OR lower(COALESCE(p_currency, '')) <> 'jpy' THEN
                                                      RETURN jsonb_build_object('success', false, 'errorMessage', '決済情報が不正です');
                                                        END IF;

                                                          SELECT * INTO v_order
                                                            FROM public.payment_orders
                                                              WHERE id = p_order_id
                                                                FOR UPDATE;

                                                                  IF NOT FOUND OR v_order.payment_type <> 'coin_purchase' THEN
                                                                      RETURN jsonb_build_object('success', false, 'errorMessage', '購入注文が見つかりません');
                                                                        END IF;

                                                                          IF v_order.status IN ('paid','paid_review') THEN
                                                                              IF v_order.stripe_checkout_session_id IS DISTINCT FROM p_checkout_session_id
                                                                                     OR v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id
                                                                                            OR v_order.amount_jpy IS DISTINCT FROM p_paid_amount
                                                                                                   OR v_order.currency IS DISTINCT FROM lower(p_currency) THEN
                                                                                                         RETURN jsonb_build_object('success', false, 'errorMessage', '処理済み注文の決済情報が一致しません');
                                                                                                             END IF;
                                                                                                                 RETURN jsonb_build_object(
                                                                                                                       'success', true,
                                                                                                                             'alreadyProcessed', true,
                                                                                                                                   'reviewRequired', (v_order.status = 'paid_review'),
                                                                                                                                         'status', v_order.status
                                                                                                                                             );
                                                                                                                                               END IF;

                                                                                                                                                 IF v_order.status <> 'pending'
                                                                                                                                                      OR (v_order.stripe_payment_intent_id IS NOT NULL AND v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id)
                                                                                                                                                           OR v_order.stripe_checkout_session_id IS DISTINCT FROM p_checkout_session_id
                                                                                                                                                                OR v_order.amount_jpy IS DISTINCT FROM p_paid_amount
                                                                                                                                                                     OR v_order.currency IS DISTINCT FROM lower(p_currency)
                                                                                                                                                                          OR v_order.coin_amount::bigint * v_order.coin_rate_yen::bigint <> v_order.amount_jpy::bigint THEN
                                                                                                                                                                              RETURN jsonb_build_object('success', false, 'errorMessage', '決済情報が注文内容と一致しません');
                                                                                                                                                                                END IF;

                                                                                                                                                                                  SELECT id INTO v_existing_order_id
                                                                                                                                                                                    FROM public.payment_orders
                                                                                                                                                                                      WHERE stripe_payment_intent_id = p_payment_intent_id
                                                                                                                                                                                          AND id <> v_order.id;
                                                                                                                                                                                            IF FOUND THEN
                                                                                                                                                                                                RETURN jsonb_build_object('success', false, 'errorMessage', 'Payment Intentは別注文で使用済みです');
                                                                                                                                                                                                  END IF;

                                                                                                                                                                                                    -- Serialize fulfillment against account-status changes that update this row.
                                                                                                                                                                                                      SELECT COALESCE(coin_balance, 0), account_status
                                                                                                                                                                                                        INTO v_balance, v_account_status
                                                                                                                                                                                                          FROM public.users
                                                                                                                                                                                                            WHERE id = v_order.payer_user_id
                                                                                                                                                                                                              FOR UPDATE;

                                                                                                                                                                                                                IF NOT FOUND THEN
                                                                                                                                                                                                                    RETURN jsonb_build_object('success', false, 'errorMessage', '購入ユーザーが見つかりません');
                                                                                                                                                                                                                      END IF;

                                                                                                                                                                                                                        SELECT EXISTS (
                                                                                                                                                                                                                            SELECT 1 FROM public.stripe_payment_incidents
                                                                                                                                                                                                                                WHERE payment_order_id = v_order.id
                                                                                                                                                                                                                                  ) INTO v_has_incident;

                                                                                                                                                                                                                                    IF v_account_status IS DISTINCT FROM 'active' OR v_has_incident THEN
                                                                                                                                                                                                                                        UPDATE public.payment_orders
                                                                                                                                                                                                                                            SET status = 'paid_review',
                                                                                                                                                                                                                                                    stripe_payment_intent_id = p_payment_intent_id,
                                                                                                                                                                                                                                                            paid_at = now(),
                                                                                                                                                                                                                                                                    updated_at = now()
                                                                                                                                                                                                                                                                        WHERE id = v_order.id;

                                                                                                                                                                                                                                                                            IF v_account_status IS DISTINCT FROM 'active' THEN
                                                                                                                                                                                                                                                                                  INSERT INTO public.stripe_payment_incidents (
                                                                                                                                                                                                                                                                                          payment_order_id, incident_type, stripe_payment_intent_id,
                                                                                                                                                                                                                                                                                                  amount_jpy, currency, details
                                                                                                                                                                                                                                                                                                        ) VALUES (
                                                                                                                                                                                                                                                                                                                v_order.id, 'paid_after_account_withdrawal', p_payment_intent_id,
                                                                                                                                                                                                                                                                                                                        v_order.amount_jpy, 'jpy',
                                                                                                                                                                                                                                                                                                                                jsonb_build_object('account_status_at_fulfillment', v_account_status)
                                                                                                                                                                                                                                                                                                                                      )
                                                                                                                                                                                                                                                                                                                                            ON CONFLICT (payment_order_id, incident_type) DO NOTHING;
                                                                                                                                                                                                                                                                                                                                                END IF;

                                                                                                                                                                                                                                                                                                                                                    UPDATE public.stripe_payment_incidents
                                                                                                                                                                                                                                                                                                                                                        SET stripe_payment_intent_id = p_payment_intent_id
                                                                                                                                                                                                                                                                                                                                                            WHERE payment_order_id = v_order.id
                                                                                                                                                                                                                                                                                                                                                                  AND stripe_payment_intent_id IS NULL;

                                                                                                                                                                                                                                                                                                                                                                      RETURN jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                            'success', true,
                                                                                                                                                                                                                                                                                                                                                                                  'alreadyProcessed', false,
                                                                                                                                                                                                                                                                                                                                                                                        'reviewRequired', true,
                                                                                                                                                                                                                                                                                                                                                                                              'reviewReason', CASE WHEN v_has_incident THEN 'payment_incident' ELSE 'account_withdrawn' END,
                                                                                                                                                                                                                                                                                                                                                                                                    'status', 'paid_review',
                                                                                                                                                                                                                                                                                                                                                                                                          'coinAmount', 0
                                                                                                                                                                                                                                                                                                                                                                                                              );
                                                                                                                                                                                                                                                                                                                                                                                                                END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                  v_new_balance := v_balance::bigint + v_order.coin_amount::bigint;

                                                                                                                                                                                                                                                                                                                                                                                                                    -- Paid successfully, but coins are not credited when the integer balance limit is exceeded.
                                                                                                                                                                                                                                                                                                                                                                                                                      IF v_new_balance > 2147483647 THEN
                                                                                                                                                                                                                                                                                                                                                                                                                          UPDATE public.payment_orders
                                                                                                                                                                                                                                                                                                                                                                                                                              SET status = 'paid_review',
                                                                                                                                                                                                                                                                                                                                                                                                                                      stripe_payment_intent_id = p_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                              paid_at = now(),
                                                                                                                                                                                                                                                                                                                                                                                                                                                      updated_at = now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                          WHERE id = v_order.id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                              INSERT INTO public.stripe_payment_incidents (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                    payment_order_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                          incident_type,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                stripe_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      amount_jpy,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            currency,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  details
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      ) VALUES (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            v_order.id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'balance_overflow',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        p_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              v_order.amount_jpy,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    'jpy',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'coin_balance_before', v_balance,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'coin_amount', v_order.coin_amount,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'attempted_balance', v_new_balance,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'maximum_balance', 2147483647
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    )
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        ON CONFLICT (payment_order_id, incident_type) DO NOTHING;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            RETURN jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'success', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        'alreadyProcessed', false,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              'reviewRequired', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    'reviewReason', 'balance_overflow',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'status', 'paid_review',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                'coinAmount', 0
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    );
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        v_idempotency_key := 'stripe_purchase:' || v_order.id::text;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          UPDATE public.users
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            SET coin_balance = v_new_balance::integer
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              WHERE id = v_order.payer_user_id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                INSERT INTO public.coin_transactions (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    user_id, amount, transaction_type, description, balance_after,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        created_by_user_id, idempotency_key
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          ) VALUES (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              v_order.payer_user_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  v_order.coin_amount,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'purchase_credit',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'Stripeコイン購入（' || v_order.amount_jpy::text || '円）',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              v_new_balance::integer,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  v_order.payer_user_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      v_idempotency_key
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        );

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          UPDATE public.payment_orders
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            SET status = 'paid',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  stripe_payment_intent_id = p_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        paid_at = now(),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              updated_at = now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                WHERE id = v_order.id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  RETURN jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'success', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'alreadyProcessed', false,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              'reviewRequired', false,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'status', 'paid',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'coinAmount', v_order.coin_amount,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'balanceAfter', v_new_balance::integer
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            );
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            END;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            $$;


ALTER FUNCTION "public"."complete_stripe_coin_purchase"("p_order_id" "uuid", "p_checkout_session_id" "text", "p_payment_intent_id" "text", "p_paid_amount" integer, "p_currency" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."configured_coin_fee"("p_transaction_type" "text", "p_default_amount" integer) RETURNS integer
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT COALESCE(
    (
      SELECT CASE p_transaction_type
        WHEN 'application_fee'
          THEN s.application_fee_coins
        WHEN 'direct_invite_fee'
          THEN s.direct_invitation_fee_coins
        WHEN 'match_fee'
          THEN s.match_fee_coins
        ELSE p_default_amount
      END
      FROM public.coin_rate_settings AS s
      WHERE s.id = 1
    ),
    p_default_amount
  );
$$;


ALTER FUNCTION "public"."configured_coin_fee"("p_transaction_type" "text", "p_default_amount" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."configured_lesson_fee"("p_lesson_fee" integer) RETURNS integer
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT CASE
    WHEN p_lesson_fee = 0
      THEN s.free_lesson_match_fee_coins
    ELSE CEIL(
      p_lesson_fee * s.paid_lesson_fee_percent / 100.0
    )::integer
  END
  FROM public.coin_rate_settings AS s
  WHERE s.id = 1;
$$;


ALTER FUNCTION "public"."configured_lesson_fee"("p_lesson_fee" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_band_with_leader"("p_performer_id" "uuid", "p_name" "text", "p_description" "text" DEFAULT NULL::"text") RETURNS TABLE("band_id" "uuid", "band_name" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_band_id uuid;
  v_name text;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_performer_id IS NULL
     OR p_name IS NULL
     OR char_length(trim(p_name)) < 1
     OR char_length(trim(p_name)) > 100 THEN
    RAISE EXCEPTION 'バンド名が正しくありません';
  END IF;

  -- 指定された演奏者プロフィールが存在することを確認
  PERFORM 1
  FROM public.performers
  WHERE id = p_performer_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION '演奏者プロフィールが見つかりません';
  END IF;

  INSERT INTO public.bands (
    name,
    description,
    created_by_performer_id
  )
  VALUES (
    trim(p_name),
    NULLIF(trim(COALESCE(p_description, '')), ''),
    p_performer_id
  )
  RETURNING id, name
  INTO v_band_id, v_name;

  INSERT INTO public.band_members (
    band_id,
    performer_id,
    role,
    status
  )
  VALUES (
    v_band_id,
    p_performer_id,
    'leader',
    'active'
  );

  RETURN QUERY SELECT v_band_id, v_name;
END;
$$;


ALTER FUNCTION "public"."create_band_with_leader"("p_performer_id" "uuid", "p_name" "text", "p_description" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_facility_invitation_with_coins"("p_facility_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text" DEFAULT NULL::"text") RETURNS TABLE("success" boolean, "application_id" "uuid", "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_application_id uuid;
  v_coin_result record;
  v_idempotency_key text;
  v_facility_balance integer;
  v_required_fee integer := 100;
  v_attempt_id uuid := gen_random_uuid();
  v_existing_id uuid;
  v_existing_status text;
  v_request_status text;
BEGIN
    PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT pr.status
    INTO v_request_status
  FROM public.performance_requests pr
  INNER JOIN public.facilities f
    ON f.id = pr.facility_id
  WHERE pr.id = p_request_id
    AND f.user_id = p_facility_user_id
  FOR UPDATE OF pr;

  IF NOT FOUND THEN
    RETURN QUERY
    SELECT
      false,
      NULL::uuid,
      NULL::integer,
      '案件が存在しないか、操作する権限がありません'::text;
    RETURN;
  END IF;

  -- 2. 募集中の案件だけ許可
  IF v_request_status <> 'open' THEN
    RETURN QUERY
    SELECT
      false,
      NULL::uuid,
      NULL::integer,
      'この案件は現在、直接オファーを受け付けていません'::text;
    RETURN;
  END IF;

  -- 3. 演奏者の存在を確認
  IF NOT EXISTS (
    SELECT 1
    FROM public.performers p
    WHERE p.id = p_performer_id
  ) THEN
    RETURN QUERY
    SELECT
      false,
      NULL::uuid,
      NULL::integer,
      '指定された演奏者が存在しません'::text;
    RETURN;
  END IF;

  -- 依頼時は徴収せず、施設の残高だけを確認する。
  SELECT COALESCE(s.direct_invitation_fee_coins, 100)
  INTO v_required_fee
  FROM public.coin_rate_settings s
  WHERE s.id = 1;
  IF NOT FOUND THEN v_required_fee := 100; END IF;
  IF v_required_fee < 1 OR v_required_fee > 1000000 THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '直接依頼手数料の設定値が不正です'::text;
    RETURN;
  END IF;

  SELECT u.coin_balance INTO v_facility_balance
  FROM public.users u WHERE u.id = p_facility_user_id;

  IF NOT FOUND THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '施設ユーザー情報が見つかりません'::text;
    RETURN;
  END IF;

  IF COALESCE(v_facility_balance, 0) < v_required_fee THEN
    RETURN QUERY SELECT false, NULL::uuid, v_facility_balance,
      'コイン不足のため直接依頼できません'::text;
    RETURN;
  END IF;

  -- 4. 同じ案件・演奏者の既存応募を確認。期限切れ／却下済みなら再依頼可能。
  SELECT a.id, a.status
  INTO v_existing_id, v_existing_status
  FROM public.applications a
  WHERE a.request_id = p_request_id
    AND a.performer_id = p_performer_id
  FOR UPDATE;

  IF v_existing_id IS NOT NULL AND v_existing_status = 'pending' AND EXISTS (
    SELECT 1 FROM public.application_attempts aa
    WHERE aa.application_id = v_existing_id
      AND aa.status = 'pending' AND aa.expires_at <= now()
  ) THEN
    UPDATE public.application_attempts
    SET status = 'expired', updated_at = now()
    WHERE application_id = v_existing_id
      AND status = 'pending' AND expires_at <= now();
    UPDATE public.applications SET status = 'rejected'
    WHERE id = v_existing_id AND status = 'pending';
    v_existing_status := 'rejected';
  END IF;

  IF v_existing_id IS NOT NULL AND v_existing_status IN ('pending', 'accepted') THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      'この演奏者にはすでに応募または依頼済みです'::text;
    RETURN;
  END IF;

  -- 5. 既存の冪等性キーを維持
  v_idempotency_key :=
    'direct_invite_fee:'
    || p_request_id::text
    || ':'
    || p_performer_id::text;

  -- 6. 直接オファーを登録。既存の却下済み応募は同じ行を再利用する。
  BEGIN
    IF v_existing_id IS NOT NULL THEN
      UPDATE public.applications
      SET message = NULLIF(p_message, ''), status = 'pending',
          source = 'facility_invite', band_id = NULL
      WHERE id = v_existing_id
      RETURNING id INTO v_application_id;

      UPDATE public.application_attempts
      SET status = 'rejected', updated_at = now()
      WHERE application_id = v_application_id AND status = 'pending';
    ELSE
      INSERT INTO public.applications (
        request_id, performer_id, message, status, source, band_id
      ) VALUES (
        p_request_id, p_performer_id, NULLIF(p_message, ''),
        'pending', 'facility_invite', NULL
      ) RETURNING id INTO v_application_id;
    END IF;

  EXCEPTION WHEN unique_violation THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      'この演奏者にはすでに応募または依頼済みです'::text;
    RETURN;
  END;

  -- 依頼作成時には徴収しない。成立時の原子処理で徴収する。
  INSERT INTO public.application_attempts (
    id, application_id, request_id, performer_id, band_id, payer_user_id,
    source, fee_type, fee_amount, fee_due, status, started_at, expires_at
  ) VALUES (
    v_attempt_id, v_application_id, p_request_id, p_performer_id, NULL,
    p_facility_user_id, 'facility_invite', 'direct_invite_fee',
    v_required_fee, true, 'pending', now(), now() + interval '7 days'
  );

  RETURN QUERY
  SELECT
    true,
    v_application_id,
    v_facility_balance,
    NULL::text;
END;
$$;


ALTER FUNCTION "public"."create_facility_invitation_with_coins"("p_facility_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_lesson_offer"("p_performer_id" "uuid", "p_title" "text", "p_description" "text" DEFAULT NULL::"text", "p_instruments" "text"[] DEFAULT '{}'::"text"[], "p_genres" "text"[] DEFAULT '{}'::"text"[], "p_area" "text" DEFAULT NULL::"text", "p_lesson_date" "date" DEFAULT NULL::"date", "p_start_time" time without time zone DEFAULT NULL::time without time zone, "p_end_time" time without time zone DEFAULT NULL::time without time zone, "p_lesson_fee" integer DEFAULT 0, "p_capacity" integer DEFAULT 5) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user_id uuid;
  v_offer_id uuid;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_performer_id IS NULL OR p_title IS NULL OR btrim(p_title) = ''
     OR length(p_title) > 120 OR p_lesson_fee IS NULL OR p_lesson_fee < 0
     OR p_capacity IS NULL OR p_capacity < 1 OR p_capacity > 100 THEN
    RETURN jsonb_build_object('success', false, 'error', '募集内容、料金、定員の指定が正しくありません');
  END IF;
  IF NOT (p_lesson_date IS NULL AND p_start_time IS NULL AND p_end_time IS NULL)
     AND (p_lesson_date IS NULL OR p_start_time IS NULL OR p_end_time IS NULL OR p_end_time <= p_start_time) THEN
    RETURN jsonb_build_object('success', false, 'error', '日時を設定する場合は日付・開始時間・終了時間が必要です');
  END IF;
  IF p_lesson_date IS NOT NULL
     AND p_lesson_date < (now() AT TIME ZONE 'Asia/Tokyo')::date THEN
    RETURN jsonb_build_object('success', false, 'error', '過去の日付ではレッスン募集を登録できません');
  END IF;

  SELECT p.user_id INTO v_user_id FROM public.performers p WHERE p.id = p_performer_id;
  IF NOT FOUND OR v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', '演奏者プロフィールが見つかりません');
  END IF;


  INSERT INTO public.lesson_offers (
    performer_id, title, description, instruments, genres, area,
    lesson_date, start_time, end_time, lesson_fee, capacity, status, reserved_coins
  ) VALUES (
    p_performer_id, btrim(p_title), NULLIF(btrim(COALESCE(p_description, '')), ''),
    COALESCE(p_instruments, '{}'), COALESCE(p_genres, '{}'),
    NULLIF(btrim(COALESCE(p_area, '')), ''), p_lesson_date, p_start_time,
    p_end_time, p_lesson_fee, p_capacity, 'open', 0
  ) RETURNING id INTO v_offer_id;

  RETURN jsonb_build_object(
    'success', true, 'offer_id', v_offer_id,
    'message', 'レッスン募集を登録しました。コインはマッチング成立時に徴収されます'
  );
END;
$$;


ALTER FUNCTION "public"."create_lesson_offer"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_lesson_offer_with_levels"("p_performer_id" "uuid", "p_title" "text", "p_description" "text" DEFAULT NULL::"text", "p_instruments" "text"[] DEFAULT '{}'::"text"[], "p_genres" "text"[] DEFAULT '{}'::"text"[], "p_area" "text" DEFAULT NULL::"text", "p_lesson_date" "date" DEFAULT NULL::"date", "p_start_time" time without time zone DEFAULT NULL::time without time zone, "p_end_time" time without time zone DEFAULT NULL::time without time zone, "p_lesson_fee" integer DEFAULT 0, "p_capacity" integer DEFAULT 5, "p_target_levels" "text"[] DEFAULT ARRAY['初心者'::"text", 'アマ'::"text", 'プロ'::"text"]) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_result jsonb;
  v_offer_id uuid;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 対象ランクの入力を検証
  IF p_target_levels IS NULL
     OR cardinality(p_target_levels) = 0
     OR EXISTS (
       SELECT 1
       FROM unnest(p_target_levels) AS lv(level)
       WHERE lv.level NOT IN ('初心者', 'アマ', 'プロ')
     )
  THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', '対象ランクを1つ以上選択してください'
    );
  END IF;

  -- 既存の登録関数で、募集作成とコイン仮押さえを実行
  v_result := public.create_lesson_offer(
    p_performer_id,
    p_title,
    p_description,
    p_instruments,
    p_genres,
    p_area,
    p_lesson_date,
    p_start_time,
    p_end_time,
    p_lesson_fee,
    p_capacity
  );

  -- 既存関数が失敗した場合は、その結果を返す
  IF COALESCE((v_result ->> 'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  v_offer_id := (v_result ->> 'offer_id')::uuid;

  -- 作成した募集に対象ランクを保存
  UPDATE public.lesson_offers
  SET target_levels = ARRAY(
    SELECT DISTINCT lv.level
    FROM unnest(p_target_levels) WITH ORDINALITY AS lv(level, ord)
    ORDER BY lv.level
  )
  WHERE id = v_offer_id;

  RETURN v_result || jsonb_build_object(
    'target_levels', p_target_levels
  );
END;
$$;


ALTER FUNCTION "public"."create_lesson_offer_with_levels"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_lesson_offer_with_levels_and_address"("p_performer_id" "uuid", "p_title" "text", "p_description" "text" DEFAULT NULL::"text", "p_instruments" "text"[] DEFAULT '{}'::"text"[], "p_genres" "text"[] DEFAULT '{}'::"text"[], "p_area" "text" DEFAULT NULL::"text", "p_lesson_date" "date" DEFAULT NULL::"date", "p_start_time" time without time zone DEFAULT NULL::time without time zone, "p_end_time" time without time zone DEFAULT NULL::time without time zone, "p_lesson_fee" integer DEFAULT 0, "p_capacity" integer DEFAULT 5, "p_target_levels" "text"[] DEFAULT ARRAY['初心者'::"text", 'アマ'::"text", 'プロ'::"text"], "p_address" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_result jsonb;
  v_offer_id uuid;
  v_address text;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_target_levels IS NULL
     OR cardinality(p_target_levels) = 0
     OR EXISTS (
       SELECT 1
       FROM unnest(p_target_levels) AS lv(level)
       WHERE lv.level NOT IN ('初心者', 'アマ', 'プロ')
     )
  THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', '対象ランクを1つ以上選択してください'
    );
  END IF;

  v_address := NULLIF(btrim(p_address), '');

  v_result := public.create_lesson_offer(
    p_performer_id,
    p_title,
    p_description,
    p_instruments,
    p_genres,
    p_area,
    p_lesson_date,
    p_start_time,
    p_end_time,
    p_lesson_fee,
    p_capacity
  );

  IF COALESCE((v_result ->> 'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  v_offer_id := (v_result ->> 'offer_id')::uuid;

  UPDATE public.lesson_offers
  SET
    target_levels = ARRAY(
      SELECT DISTINCT lv.level
      FROM unnest(p_target_levels) WITH ORDINALITY AS lv(level, ord)
      ORDER BY lv.level
    ),
    address = v_address
  WHERE id = v_offer_id;

  RETURN v_result || jsonb_build_object(
    'target_levels', p_target_levels,
    'address', v_address
  );
END;
$$;


ALTER FUNCTION "public"."create_lesson_offer_with_levels_and_address"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[], "p_address" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_review_with_reward"("p_match_id" "uuid", "p_reviewer_id" "uuid", "p_reviewee_id" "uuid", "p_rating" integer, "p_comment" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match record;
  v_review_id uuid;
  v_reward_user_id uuid;
  v_balance integer;
  v_new_balance integer;
  v_reward_key text;
  v_reward_amount integer := 0;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 評価点の検証
  IF p_rating IS NULL OR p_rating < 1 OR p_rating > 5 THEN
    RAISE EXCEPTION '評価は1〜5の整数で入力してください';
  END IF;

  -- マッチング行をロックして取得
  SELECT
    m.id,
    m.request_id,
    m.performer_id,
    m.status,
    m.performance_status,
    m.completed_at,
    p.user_id AS performer_user_id,
    f.user_id AS facility_user_id
  INTO v_match
  FROM public.matches m
  JOIN public.performers p
    ON p.id = m.performer_id
  JOIN public.performance_requests pr
    ON pr.id = m.request_id
  JOIN public.facilities f
    ON f.id = pr.facility_id
  WHERE m.id = p_match_id
  FOR UPDATE OF m;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'マッチングが見つかりません';
  END IF;

  -- 演奏完了後のみ評価可能
  IF v_match.performance_status IS DISTINCT FROM 'completed'
     OR v_match.completed_at IS NULL THEN
    RAISE EXCEPTION '演奏完了後に評価できます';
  END IF;

  -- キャンセル済みマッチングは評価不可
  IF v_match.status = 'cancelled' THEN
    RAISE EXCEPTION 'キャンセルされたマッチングは評価できません';
  END IF;

  -- 評価者・評価対象の組み合わせを検証
  IF p_reviewer_id = v_match.facility_user_id THEN
    -- 施設が演奏者を評価する
    IF p_reviewee_id IS DISTINCT FROM v_match.performer_user_id THEN
      RAISE EXCEPTION '評価対象が正しくありません';
    END IF;

    -- 報酬の受取人は演奏者
    v_reward_user_id := v_match.performer_user_id;
    v_reward_amount := p_rating;

  ELSIF p_reviewer_id = v_match.performer_user_id THEN
    -- 演奏者が施設を評価する
    IF p_reviewee_id IS DISTINCT FROM v_match.facility_user_id THEN
      RAISE EXCEPTION '評価対象が正しくありません';
    END IF;

    -- 演奏者による評価投稿には報酬を付与しない
    v_reward_user_id := NULL;
    v_reward_amount := 0;

  ELSE
    RAISE EXCEPTION '評価する権限がありません';
  END IF;

  -- 同じ評価者による二重評価を防止
  IF EXISTS (
    SELECT 1
    FROM public.reviews
    WHERE match_id = p_match_id
      AND reviewer_id = p_reviewer_id
  ) THEN
    RAISE EXCEPTION 'このマッチングはすでに評価済みです';
  END IF;

  -- 評価を保存
  INSERT INTO public.reviews (
    match_id,
    reviewer_id,
    reviewee_id,
    rating,
    comment
  )
  VALUES (
    p_match_id,
    p_reviewer_id,
    p_reviewee_id,
    p_rating,
    NULLIF(BTRIM(p_comment), '')
  )
  RETURNING id INTO v_review_id;

  -- 施設が評価した場合のみ演奏者に報酬を付与
  IF v_reward_user_id IS NOT NULL AND v_reward_amount > 0 THEN
    v_reward_key :=
      'review_reward:' || p_match_id::text || ':' || p_reviewer_id::text;

    -- 残高をロック
    SELECT COALESCE(coin_balance, 0)
    INTO v_balance
    FROM public.users
    WHERE id = v_reward_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION '報酬の受取人が見つかりません';
    END IF;

    -- 報酬の二重付与を防止
    IF EXISTS (
      SELECT 1
      FROM public.coin_transactions
      WHERE idempotency_key = v_reward_key
    ) THEN
      RAISE EXCEPTION 'この評価報酬はすでに付与されています';
    END IF;

    UPDATE public.users
    SET coin_balance = COALESCE(coin_balance, 0) + v_reward_amount
    WHERE id = v_reward_user_id
    RETURNING coin_balance INTO v_new_balance;

    INSERT INTO public.coin_transactions (
      user_id,
      amount,
      transaction_type,
      description,
      balance_after,
      request_id,
      match_id,
      created_by_user_id,
      idempotency_key
    )
    VALUES (
      v_reward_user_id,
      v_reward_amount,
      'review_reward',
      '施設からの評価投稿報酬（' || p_rating || '点）',
      v_new_balance,
      v_match.request_id,
      p_match_id,
      p_reviewer_id,
      v_reward_key
    );
  ELSE
    SELECT COALESCE(coin_balance, 0)
    INTO v_new_balance
    FROM public.users
    WHERE id = p_reviewer_id;
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'reviewId', v_review_id,
    'rewardAmount', v_reward_amount,
    'rewardUserId', v_reward_user_id,
    'balanceAfter', v_new_balance
  );
END;
$$;


ALTER FUNCTION "public"."create_review_with_reward"("p_match_id" "uuid", "p_reviewer_id" "uuid", "p_reviewee_id" "uuid", "p_rating" integer, "p_comment" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."delete_open_performance_request_atomic"("p_request_id" "uuid", "p_facility_id" "uuid", "p_line_user_id" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request public.performance_requests%ROWTYPE;
  v_application_count bigint;
  v_match_count bigint;
  v_attempt_count bigint;
  v_deleted_id uuid;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_request_id IS NULL OR p_facility_id IS NULL
     OR NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invalid_input');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE contype = 'f'
      AND confrelid = 'public.performance_requests'::regclass
      AND conrelid NOT IN (
        'public.applications'::regclass,
        'public.matches'::regclass,
        'public.application_attempts'::regclass,
        'public.coin_transactions'::regclass
      )
  ) OR EXISTS (
    SELECT 1
    FROM pg_trigger
    WHERE tgrelid = 'public.performance_requests'::regclass
      AND NOT tgisinternal
      AND (tgtype & 8) = 8
      AND tgname <> 'trg_global_mutation_gate'
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'unreviewed_dependency');
  END IF;

  SELECT * INTO v_request
  FROM public.performance_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_found');
  END IF;

  IF v_request.facility_id IS DISTINCT FROM p_facility_id THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_owner');
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.facilities f
    JOIN public.users u ON u.id = f.user_id
    WHERE f.id = p_facility_id
      AND u.account_status = 'active'
      AND u.line_user_id = p_line_user_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'facility_inactive');
  END IF;

  IF v_request.status <> 'open' THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_open');
  END IF;

  SELECT COUNT(*) INTO v_application_count
  FROM public.applications WHERE request_id = p_request_id;

  IF v_application_count > 0 THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'has_applications', 'count', v_application_count);
  END IF;

  SELECT COUNT(*) INTO v_match_count
  FROM public.matches WHERE request_id = p_request_id;

  IF v_match_count > 0 THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'has_matches', 'count', v_match_count);
  END IF;

  SELECT COUNT(*) INTO v_attempt_count
  FROM public.application_attempts WHERE request_id = p_request_id;

  IF v_attempt_count > 0 THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'has_application_attempts', 'count', v_attempt_count);
  END IF;

  DELETE FROM public.performance_requests
  WHERE id = p_request_id
    AND facility_id = p_facility_id
    AND status = 'open'
  RETURNING id INTO v_deleted_id;

  IF v_deleted_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'delete_compare_and_set_failed');
  END IF;

  RETURN jsonb_build_object('success', true, 'deletedRequestId', v_deleted_id);
END;
$$;


ALTER FUNCTION "public"."delete_open_performance_request_atomic"("p_request_id" "uuid", "p_facility_id" "uuid", "p_line_user_id" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."digest"("data" "text", "type" "text") RETURNS "bytea"
    LANGUAGE "sql" IMMUTABLE STRICT PARALLEL SAFE
    SET "search_path" TO 'pg_catalog', 'extensions'
    AS $$
  SELECT extensions.digest(data, type);
$$;


ALTER FUNCTION "public"."digest"("data" "text", "type" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."disband_band"("p_band_id" "uuid", "p_performer_id" "uuid") RETURNS TABLE("success" boolean, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_status text;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_band_id IS NULL OR p_performer_id IS NULL THEN
    RETURN QUERY
    SELECT false, '指定内容が正しくありません'::text;
    RETURN;
  END IF;

  -- バンドをロックし、同時実行による競合を防ぐ
  SELECT b.status
  INTO v_status
  FROM public.bands b
  WHERE b.id = p_band_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN QUERY
    SELECT false, 'バンドが見つかりません'::text;
    RETURN;
  END IF;

  IF v_status <> 'active' THEN
    RETURN QUERY
    SELECT false, 'このバンドはすでに解散済みです'::text;
    RETURN;
  END IF;

  -- アクティブなリーダーだけが解散できる
  IF NOT EXISTS (
    SELECT 1
    FROM public.band_members bm
    WHERE bm.band_id = p_band_id
      AND bm.performer_id = p_performer_id
      AND bm.role = 'leader'
      AND bm.status = 'active'
  ) THEN
    RETURN QUERY
    SELECT false, 'バンドのリーダーだけが解散できます'::text;
    RETURN;
  END IF;

  -- 未完了の演奏が残っている場合は解散させない
  IF EXISTS (
    SELECT 1
    FROM public.matches m
    WHERE m.band_id = p_band_id
      AND m.status = 'active'
      AND m.performance_status = 'scheduled'
  ) THEN
    RETURN QUERY
    SELECT
      false,
      '未完了の演奏予定が残っています。演奏完了またはキャンセルの処理後に解散してください'::text;
    RETURN;
  END IF;

  -- 未回答の招待をキャンセル
  UPDATE public.band_invitations
  SET status = 'cancelled'
  WHERE band_id = p_band_id
    AND status = 'pending';

  -- メンバーの所属履歴は残し、所属を解除
  UPDATE public.band_members
  SET status = 'left'
  WHERE band_id = p_band_id
    AND status = 'active';

  -- バンドは削除せず、解散状態にする
  UPDATE public.bands
  SET status = 'disbanded'
  WHERE id = p_band_id;

  RETURN QUERY
  SELECT true, NULL::text;
END;
$$;


ALTER FUNCTION "public"."disband_band"("p_band_id" "uuid", "p_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enqueue_application_attempt_line_notifications"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_application public.applications%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;
  v_facility_name text;
  v_performer_name text;
  v_recipient_line_user_id text;
  v_event_key text;
  v_title text;
  v_subtitle text;
  v_button_label text;
  v_url text;
  v_alt_text text;
  v_messages jsonb;
BEGIN
  IF NEW.status <> 'pending'
     OR NEW.source NOT IN ('performer_apply', 'band_apply', 'facility_invite') THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_application
  FROM public.applications
  WHERE id = NEW.application_id;

  IF NOT FOUND OR v_application.status <> 'pending' THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_request
  FROM public.performance_requests
  WHERE id = NEW.request_id;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(NULLIF(f.name, ''), NULLIF(fu.display_name, ''), '施設')
  INTO v_facility_name
  FROM public.facilities f
  JOIN public.users fu ON fu.id = f.user_id
  WHERE f.id = v_request.facility_id;

  IF NEW.source = 'band_apply' THEN
    SELECT COALESCE(NULLIF(b.name, ''), 'バンド')
    INTO v_performer_name
    FROM public.bands b
    WHERE b.id = NEW.band_id;
  ELSE
    SELECT COALESCE(NULLIF(p.name, ''), NULLIF(pu.display_name, ''), '演奏者')
    INTO v_performer_name
    FROM public.performers p
    JOIN public.users pu ON pu.id = p.user_id
    WHERE p.id = NEW.performer_id;
  END IF;

  IF NEW.source = 'facility_invite' THEN
    SELECT u.line_user_id
    INTO v_recipient_line_user_id
    FROM public.performers p
    JOIN public.users u ON u.id = p.user_id
    WHERE p.id = NEW.performer_id
      AND u.account_status = 'active';

    v_event_key := 'application_attempt:' || NEW.id::text || ':performer';
    v_title := '施設からオファーが届きました';
    v_subtitle := '施設：' || COALESCE(v_facility_name, '施設');
    v_button_label := 'オファーを確認する';
    v_url := 'https://miniapp.line.me/2011785379-l5XCTbIf/performer/invitations/' || v_application.id::text;
    v_alt_text := '施設から演奏オファーが届きました';
  ELSE
    SELECT u.line_user_id
    INTO v_recipient_line_user_id
    FROM public.facilities f
    JOIN public.users u ON u.id = f.user_id
    WHERE f.id = v_request.facility_id
      AND u.account_status = 'active';

    v_event_key := 'application_attempt:' || NEW.id::text || ':facility';
    v_title := '新しい応募がありました';
    v_subtitle := '応募者：' || COALESCE(v_performer_name, '演奏者');
    v_button_label := '応募内容を確認する';
    v_url := 'https://miniapp.line.me/2011785379-l5XCTbIf/facility/requests/' || NEW.request_id::text || '/applications';
    v_alt_text := '案件に新しい応募がありました';
  END IF;

  IF NULLIF(v_recipient_line_user_id, '') IS NOT NULL THEN
    v_messages := jsonb_build_array(
      jsonb_build_object(
        'type', 'flex',
        'altText', v_alt_text,
        'contents', jsonb_build_object(
          'type', 'bubble',
          'size', 'kilo',
          'header', jsonb_build_object(
            'type', 'box',
            'layout', 'vertical',
            'backgroundColor', '#2563EB',
            'paddingAll', '16px',
            'contents', jsonb_build_array(
              jsonb_build_object(
                'type', 'text',
                'text', v_title,
                'color', '#FFFFFF',
                'weight', 'bold',
                'size', 'lg',
                'wrap', true
              )
            )
          ),
          'body', jsonb_build_object(
            'type', 'box',
            'layout', 'vertical',
            'spacing', 'md',
            'paddingAll', '16px',
            'contents', jsonb_build_array(
              jsonb_build_object(
                'type', 'text',
                'text', v_subtitle,
                'size', 'sm',
                'color', '#666666',
                'wrap', true
              ),
              jsonb_build_object(
                'type', 'text',
                'text', '案件：' || COALESCE(v_request.title, '案件'),
                'size', 'md',
                'weight', 'bold',
                'wrap', true
              ),
              jsonb_build_object(
                'type', 'text',
                'text', 'LINEミニアプリから内容を確認できます。',
                'size', 'sm',
                'color', '#666666',
                'wrap', true
              )
            )
          ),
          'footer', jsonb_build_object(
            'type', 'box',
            'layout', 'vertical',
            'spacing', 'sm',
            'paddingAll', '16px',
            'contents', jsonb_build_array(
              jsonb_build_object(
                'type', 'button',
                'style', 'primary',
                'color', '#2563EB',
                'action', jsonb_build_object(
                  'type', 'uri',
                  'label', v_button_label,
                  'uri', v_url
                )
              )
            )
          )
        )
      )
    );

    INSERT INTO public.line_notification_outbox (
      event_key,
      recipient_line_user_id,
      messages
    )
    VALUES (
      v_event_key,
      v_recipient_line_user_id,
      v_messages
    )
    ON CONFLICT (event_key) DO NOTHING;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."enqueue_application_attempt_line_notifications"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enqueue_line_notification"("p_event_key" "text", "p_recipient_line_user_id" "text", "p_text" "text") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_event_key IS NULL OR btrim(p_event_key) = ''
     OR p_recipient_line_user_id IS NULL OR btrim(p_recipient_line_user_id) = ''
     OR p_text IS NULL OR btrim(p_text) = '' THEN
    RETURN false;
  END IF;

  INSERT INTO public.line_notification_outbox (
    event_key, recipient_line_user_id, messages
  )
  VALUES (
    p_event_key,
    p_recipient_line_user_id,
    jsonb_build_array(jsonb_build_object('type', 'text', 'text', p_text))
  )
  ON CONFLICT (event_key) DO NOTHING;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count = 1;
END;
$$;


ALTER FUNCTION "public"."enqueue_line_notification"("p_event_key" "text", "p_recipient_line_user_id" "text", "p_text" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enqueue_match_established_line_notifications"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_title text;
BEGIN
  IF NEW.status IS DISTINCT FROM 'active' THEN
    RETURN NEW;
  END IF;

  SELECT pr.title
  INTO v_title
  FROM public.performance_requests pr
  WHERE pr.id = NEW.request_id;


  -- Notify the facility and every performer captured on the match row.
  -- One event per LINE recipient prevents duplicate rows for dual-role users.
  INSERT INTO public.line_notification_outbox (
    event_key, recipient_line_user_id, messages
  )
  SELECT DISTINCT
    'match_established:' || NEW.id::text || ':' || u.line_user_id,
    u.line_user_id,
    jsonb_build_array(
      jsonb_build_object(
        'type', 'text',
        'text', 'マッチングが成立しました。案件：' || COALESCE(v_title, '案件') || E'\n' ||
          'アプリからマッチング詳細をご確認ください。'
      )
    )
  FROM (
    SELECT f.user_id
    FROM public.performance_requests pr
    JOIN public.facilities f ON f.id = pr.facility_id
    WHERE pr.id = NEW.request_id
    UNION
    SELECT p.user_id
    FROM public.performers p
    WHERE p.id = ANY(
      CASE
        WHEN COALESCE(cardinality(NEW.participant_performer_ids), 0) > 0
          THEN NEW.participant_performer_ids
        ELSE ARRAY[NEW.performer_id]::uuid[]
      END
    )
  ) recipients
  JOIN public.users u ON u.id = recipients.user_id
  WHERE u.account_status = 'active'
    AND NULLIF(u.line_user_id, '') IS NOT NULL
  ON CONFLICT (event_key) DO NOTHING;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."enqueue_match_established_line_notifications"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."expire_pending_application_attempts"("p_limit" integer DEFAULT 500) RETURNS TABLE("expired_count" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_expired integer := 0;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  WITH due AS (
    SELECT aa.id, aa.application_id
    FROM public.application_attempts aa
    WHERE aa.status = 'pending'
      AND aa.expires_at <= now()
    ORDER BY aa.expires_at, aa.id
    FOR UPDATE SKIP LOCKED
    LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 500), 5000))
  ), expired AS (
    UPDATE public.application_attempts aa
    SET status = 'expired', updated_at = now()
    FROM due d
    WHERE aa.id = d.id
      AND aa.status = 'pending'
    RETURNING aa.application_id
  ), rejected AS (
    UPDATE public.applications a
    SET status = 'rejected'
    FROM expired e
    WHERE a.id = e.application_id
      AND a.status = 'pending'
    RETURNING a.id
  )
  SELECT count(*)::integer INTO v_expired FROM expired;

  RETURN QUERY SELECT v_expired;
END;
$$;


ALTER FUNCTION "public"."expire_pending_application_attempts"("p_limit" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."guard_stripe_payment_incident_event_ordering"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $_$
                                                                                                                                                                                                                                                                                                                                  BEGIN
                                                                                                                                                                                                                                                                                                                                    IF NEW.incident_type LIKE 'refund:%'
                                                                                                                                                                                                                                                                                                                                         OR NEW.incident_type LIKE 'dispute:%'
                                                                                                                                                                                                                                                                                                                                              OR NEW.incident_type LIKE 'charge_refunded:%' THEN
                                                                                                                                                                                                                                                                                                                                                  IF NEW.stripe_event_created IS NULL OR NEW.stripe_event_id IS NULL
                                                                                                                                                                                                                                                                                                                                                         OR btrim(NEW.stripe_event_id) = ''
                                                                                                                                                                                                                                                                                                                                                                OR NEW.stripe_event_id IS DISTINCT FROM (NEW.details ->> 'stripe_event_id') THEN
                                                                                                                                                                                                                                                                                                                                                                      RAISE EXCEPTION 'Refund/dispute incident requires trusted Stripe event ordering metadata';
                                                                                                                                                                                                                                                                                                                                                                          END IF;
                                                                                                                                                                                                                                                                                                                                                                              IF COALESCE(NEW.details ->> 'stripe_event_created', '') !~ '^[0-9]+$' THEN
                                                                                                                                                                                                                                                                                                                                                                                    RAISE EXCEPTION 'Refund/dispute incident details require Stripe event creation timestamp';
                                                                                                                                                                                                                                                                                                                                                                                        END IF;
                                                                                                                                                                                                                                                                                                                                                                                            IF (NEW.details ->> 'stripe_event_created')::bigint IS DISTINCT FROM NEW.stripe_event_created THEN
                                                                                                                                                                                                                                                                                                                                                                                                  RAISE EXCEPTION 'Stripe event ordering metadata does not match incident details';
                                                                                                                                                                                                                                                                                                                                                                                                      END IF;
                                                                                                                                                                                                                                                                                                                                                                                                        END IF;
                                                                                                                                                                                                                                                                                                                                                                                                          RETURN NEW;
                                                                                                                                                                                                                                                                                                                                                                                                          END;
                                                                                                                                                                                                                                                                                                                                                                                                          $_$;


ALTER FUNCTION "public"."guard_stripe_payment_incident_event_ordering"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."manage_completion_dispute_case"("p_case_id" "uuid", "p_admin_line_user_id" "text", "p_action_type" "text", "p_note" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match_id uuid;
  v_case public.completion_dispute_admin_cases%ROWTYPE;
  v_match public.matches%ROWTYPE;
  v_note text;
  v_now timestamptz := now();
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 入力チェック
  IF p_case_id IS NULL
     OR NULLIF(btrim(p_admin_line_user_id), '') IS NULL
     OR p_action_type NOT IN ('started', 'note', 'resolved') THEN
    RAISE EXCEPTION '入力内容が不正です。';
  END IF;

  v_note := btrim(coalesce(p_note, ''));

  IF v_note = '' OR char_length(v_note) > 2000 THEN
    RAISE EXCEPTION '記録内容は1〜2000文字で入力してください。';
  END IF;

  -- 先に対象matchを特定
  SELECT match_id
    INTO v_match_id
    FROM public.completion_dispute_admin_cases
   WHERE id = p_case_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION '異議申し立て案件が見つかりません。';
  END IF;

  -- 合意解決関数とロック順を統一するため、matchを先にロック
  SELECT *
    INTO v_match
    FROM public.matches
   WHERE id = v_match_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '対象のマッチングが見つかりません。';
  END IF;

  -- 続いて案件をロック
  SELECT *
    INTO v_case
    FROM public.completion_dispute_admin_cases
   WHERE id = p_case_id
   FOR UPDATE;

  IF NOT FOUND OR v_case.status <> 'in_progress' THEN
    RAISE EXCEPTION 'この案件は対応中ではありません。';
  END IF;

  IF p_action_type = 'resolved' THEN
    IF v_match.performance_status <> 'active'
       OR v_match.completion_disputed_at IS NULL THEN
      RAISE EXCEPTION '対象のマッチングは解決可能な異議申し立て状態ではありません。';
    END IF;

    -- 異議申し立て状態のみ解除。演奏完了・手数料徴収は行わない
    UPDATE public.matches
       SET completion_disputed_at = NULL,
           completion_disputed_by = NULL,
           completion_dispute_reason = NULL,
           completion_dispute_facility_agreed_at = NULL,
           completion_dispute_performer_agreed_at = NULL
     WHERE id = v_match_id;

    UPDATE public.completion_dispute_admin_cases
       SET status = 'resolved',
           resolution_source = 'admin',
           resolved_at = v_now,
           resolved_by_line_user_id = p_admin_line_user_id,
           resolution_note = v_note,
           updated_at = v_now
     WHERE id = p_case_id;

  END IF;

  INSERT INTO public.completion_dispute_admin_actions (
    case_id,
    admin_line_user_id,
    action_type,
    note,
    created_at
  )
  VALUES (
    p_case_id,
    p_admin_line_user_id,
    p_action_type,
    v_note,
    v_now
  );

  RETURN jsonb_build_object(
    'success', true,
    'case_id', p_case_id,
    'action_type', p_action_type,
    'status', CASE
      WHEN p_action_type = 'resolved' THEN 'resolved'
      ELSE 'in_progress'
    END
  );
END;
$$;


ALTER FUNCTION "public"."manage_completion_dispute_case"("p_case_id" "uuid", "p_admin_line_user_id" "text", "p_action_type" "text", "p_note" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."manage_stripe_payment_incident"("p_incident_id" "uuid", "p_admin_line_user_id" "text", "p_action" "text", "p_note" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_incident public.stripe_payment_incidents%ROWTYPE;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_incident_id IS NULL
     OR NULLIF(btrim(COALESCE(p_admin_line_user_id, '')), '') IS NULL
     OR p_action IS NULL
     OR p_action NOT IN ('under_review','resolved','dismissed')
     OR char_length(btrim(COALESCE(p_note, ''))) NOT BETWEEN 1 AND 2000 THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', '入力内容が不正です');
  END IF;

  SELECT * INTO v_incident
  FROM public.stripe_payment_incidents
  WHERE id = p_incident_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', '決済事故記録が見つかりません');
  END IF;

  UPDATE public.stripe_payment_incidents
  SET resolution_status = p_action,
      resolved_at = CASE WHEN p_action IN ('resolved','dismissed') THEN now() ELSE NULL END,
      resolved_by_line_user_id = CASE WHEN p_action IN ('resolved','dismissed') THEN p_admin_line_user_id ELSE NULL END
  WHERE id = p_incident_id;

  INSERT INTO public.stripe_payment_incident_actions (
    incident_id, admin_line_user_id, action_type, note
  ) VALUES (
    p_incident_id, p_admin_line_user_id, p_action, btrim(p_note)
  );

  RETURN jsonb_build_object('success', true, 'incidentId', p_incident_id, 'resolutionStatus', p_action);
END;
$$;


ALTER FUNCTION "public"."manage_stripe_payment_incident"("p_incident_id" "uuid", "p_admin_line_user_id" "text", "p_action" "text", "p_note" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_application_attempt_snapshot_mutation"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF NEW.participant_performer_ids IS DISTINCT FROM OLD.participant_performer_ids
     OR NEW.participant_snapshot_available IS DISTINCT FROM OLD.participant_snapshot_available
     OR NEW.band_name_snapshot IS DISTINCT FROM OLD.band_name_snapshot
     OR NEW.band_description_snapshot IS DISTINCT FROM OLD.band_description_snapshot
     OR NEW.band_leader_performer_id_snapshot IS DISTINCT FROM OLD.band_leader_performer_id_snapshot
     OR NEW.band_snapshot_available IS DISTINCT FROM OLD.band_snapshot_available THEN
    RAISE EXCEPTION '応募試行の参加者・バンドスナップショットは変更できません';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."prevent_application_attempt_snapshot_mutation"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_disputed_match_cancellation"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF OLD.completion_disputed_at IS NOT NULL
     AND (
       NEW.status = 'cancelled'
       OR NEW.performance_status = 'cancelled'
     )
  THEN
    RAISE EXCEPTION
      '異議申し立ての対応が完了するまでキャンセルできません'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."prevent_disputed_match_cancellation"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prevent_match_participant_snapshot_mutation"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
BEGIN
  IF NEW.participant_performer_ids IS DISTINCT FROM OLD.participant_performer_ids
     OR NEW.participant_count IS DISTINCT FROM OLD.participant_count
     OR NEW.participant_snapshot_available IS DISTINCT FROM OLD.participant_snapshot_available
     OR NEW.band_name_snapshot IS DISTINCT FROM OLD.band_name_snapshot
     OR NEW.band_description_snapshot IS DISTINCT FROM OLD.band_description_snapshot
     OR NEW.band_leader_performer_id_snapshot IS DISTINCT FROM OLD.band_leader_performer_id_snapshot
     OR NEW.band_snapshot_available IS DISTINCT FROM OLD.band_snapshot_available THEN
    RAISE EXCEPTION 'マッチング成立時の参加者・バンドスナップショットは変更できません';
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."prevent_match_participant_snapshot_mutation"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_stripe_payment_incident_ordered"("p_order_id" "uuid", "p_payment_intent_id" "text", "p_processing_event_id" "text", "p_processing_token" "uuid", "p_event_created" bigint, "p_event_type" "text", "p_incident_type" "text", "p_actual_amount" bigint, "p_actual_currency" "text", "p_object_id" "text", "p_object_status" "text", "p_reason" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
                                                                                                                                                                                                                                                                                                                                                                                                                                  DECLARE
                                                                                                                                                                                                                                                                                                                                                                                                                                    v_lease public.stripe_webhook_events%ROWTYPE;
                                                                                                                                                                                                                                                                                                                                                                                                                                      v_order public.payment_orders%ROWTYPE;
                                                                                                                                                                                                                                                                                                                                                                                                                                        v_incident public.stripe_payment_incidents%ROWTYPE;
                                                                                                                                                                                                                                                                                                                                                                                                                                          v_details jsonb;
                                                                                                                                                                                                                                                                                                                                                                                                                                            v_materially_changed boolean;
                                                                                                                                                                                                                                                                                                                                                                                                                                            BEGIN
                                                                                                                                                                                                                                                                                                                                                                                                                                              -- Must match migration 009 exactly; acquire before any row locks.
                                                                                                                                                                                                                                                                                                                                                                                                                                                PERFORM pg_advisory_xact_lock(2147483000, 20261116);

                                                                                                                                                                                                                                                                                                                                                                                                                                                  IF p_processing_event_id IS NULL OR btrim(p_processing_event_id) = ''
                                                                                                                                                                                                                                                                                                                                                                                                                                                       OR p_processing_token IS NULL
                                                                                                                                                                                                                                                                                                                                                                                                                                                            OR p_event_created IS NULL OR p_event_created < 0
                                                                                                                                                                                                                                                                                                                                                                                                                                                                 OR p_event_type IS NULL OR btrim(p_event_type) = ''
                                                                                                                                                                                                                                                                                                                                                                                                                                                                      OR p_incident_type IS NULL OR btrim(p_incident_type) = ''
                                                                                                                                                                                                                                                                                                                                                                                                                                                                           OR char_length(p_incident_type) > 255
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                OR (p_actual_amount IS NOT NULL AND p_actual_amount < 0)
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     OR (p_actual_currency IS NOT NULL AND char_length(p_actual_currency) > 16) THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         RETURN jsonb_build_object('success', false, 'errorMessage', 'Invalid incident event data');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             -- Fence the side effect with the current webhook lease. A reclaimed lease
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               -- makes an old worker unable to write an incident.
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 SELECT * INTO v_lease
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   FROM public.stripe_webhook_events
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     WHERE stripe_event_id = p_processing_event_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       FOR UPDATE;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         IF NOT FOUND
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              OR v_lease.processing_status <> 'processing'
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   OR v_lease.processing_token IS DISTINCT FROM p_processing_token
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        OR v_lease.event_type IS DISTINCT FROM p_event_type THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            RETURN jsonb_build_object('success', false, 'staleLease', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'errorMessage', 'Webhook processing lease was lost');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      IF p_order_id IS NOT NULL THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          SELECT * INTO v_order
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              FROM public.payment_orders
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  WHERE id = p_order_id AND payment_type = 'coin_purchase'
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      FOR UPDATE;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        ELSIF NULLIF(btrim(COALESCE(p_payment_intent_id, '')), '') IS NOT NULL THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            SELECT * INTO v_order
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                FROM public.payment_orders
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    WHERE stripe_payment_intent_id = p_payment_intent_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          AND payment_type = 'coin_purchase'
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              FOR UPDATE;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                ELSE
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    RETURN jsonb_build_object('success', false, 'errorMessage', 'Payment order identity is missing');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        IF NOT FOUND THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            RETURN jsonb_build_object('success', false, 'notFound', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'errorMessage', 'Coin purchase order was not found');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      IF NULLIF(btrim(COALESCE(p_payment_intent_id, '')), '') IS NOT NULL THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          IF v_order.stripe_payment_intent_id IS NOT NULL
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 AND v_order.stripe_payment_intent_id IS DISTINCT FROM p_payment_intent_id THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       RETURN jsonb_build_object('success', false,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               'errorMessage', 'Payment Intent does not match the payment order');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   END IF;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       IF v_order.stripe_payment_intent_id IS NULL THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             UPDATE public.payment_orders
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   SET stripe_payment_intent_id = p_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             updated_at = now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   WHERE id = v_order.id;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       END IF;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           SELECT * INTO v_incident
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             FROM public.stripe_payment_incidents
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               WHERE payment_order_id = v_order.id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   AND incident_type = p_incident_type
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     FOR UPDATE;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       IF FOUND THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           -- Old rows have no Stripe event timestamp. Guessing their order from
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               -- recorded_at would be unsafe, so require explicit reconciliation.
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   IF v_incident.stripe_event_created IS NULL
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          OR v_incident.stripe_event_id IS NULL THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                RETURN jsonb_build_object('success', false, 'legacyOrderingUnknown', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        'errorMessage', 'Existing incident has no trusted Stripe event ordering metadata');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                IF p_event_created < v_incident.stripe_event_created THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      RETURN jsonb_build_object('success', true, 'recorded', false, 'staleEvent', true);
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          END IF;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              IF p_event_created = v_incident.stripe_event_created THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    IF p_processing_event_id = v_incident.stripe_event_id THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            RETURN jsonb_build_object('success', true, 'recorded', false, 'staleEvent', true);
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  END IF;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        -- Stripe's created timestamp has one-second precision. Do not pretend
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              -- that lexical event-ID order is chronological; fail closed for a
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    -- distinct event in the same second and leave the current incident intact.
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          RETURN jsonb_build_object('success', false, 'ambiguousOrdering', true,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'errorMessage', 'Distinct Stripe events share the same creation second; manual reconciliation is required');
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      END IF;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          v_details := jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              'stripe_event_id', p_processing_event_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'stripe_event_created', p_event_created,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'stripe_event_type', p_event_type,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'stripe_object_id', p_object_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              'stripe_object_status', p_object_status,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'actual_amount', p_actual_amount,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'actual_currency', CASE WHEN p_actual_currency IS NULL THEN NULL ELSE lower(p_actual_currency) END,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          'reason', p_reason,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              'recorded_at', now()
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                );

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  IF NOT FOUND THEN
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      INSERT INTO public.stripe_payment_incidents (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            payment_order_id, incident_type, stripe_payment_intent_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  amount_jpy, currency, details, resolution_status,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        stripe_event_created, stripe_event_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            ) VALUES (
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  v_order.id, p_incident_type,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        COALESCE(NULLIF(btrim(COALESCE(p_payment_intent_id, '')), ''), v_order.stripe_payment_intent_id),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              v_order.amount_jpy, 'jpy', v_details, 'open',
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    p_event_created, p_processing_event_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        );
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            RETURN jsonb_build_object('success', true, 'recorded', true, 'created', true);
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              END IF;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                v_materially_changed :=
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    (v_incident.details -> 'stripe_event_type') IS DISTINCT FROM (v_details -> 'stripe_event_type')
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        OR (v_incident.details -> 'stripe_object_status') IS DISTINCT FROM (v_details -> 'stripe_object_status')
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            OR (v_incident.details -> 'actual_amount') IS DISTINCT FROM (v_details -> 'actual_amount')
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                OR (v_incident.details -> 'actual_currency') IS DISTINCT FROM (v_details -> 'actual_currency')
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    OR (v_incident.details -> 'reason') IS DISTINCT FROM (v_details -> 'reason');

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      UPDATE public.stripe_payment_incidents
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        SET stripe_payment_intent_id = COALESCE(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                NULLIF(btrim(COALESCE(p_payment_intent_id, '')), ''), stripe_payment_intent_id
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      ),
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            details = v_details,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  stripe_event_created = p_event_created,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        stripe_event_id = p_processing_event_id,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              resolution_status = CASE WHEN v_materially_changed THEN 'open' ELSE resolution_status END,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    resolved_at = CASE WHEN v_materially_changed THEN NULL ELSE resolved_at END,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          resolved_by_line_user_id = CASE WHEN v_materially_changed THEN NULL ELSE resolved_by_line_user_id END
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            WHERE id = v_incident.id;

                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              RETURN jsonb_build_object(
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  'success', true, 'recorded', true, 'created', false,
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      'materiallyChanged', v_materially_changed
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        );
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        END;
                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        $$;


ALTER FUNCTION "public"."record_stripe_payment_incident_ordered"("p_order_id" "uuid", "p_payment_intent_id" "text", "p_processing_event_id" "text", "p_processing_token" "uuid", "p_event_created" bigint, "p_event_type" "text", "p_incident_type" "text", "p_actual_amount" bigint, "p_actual_currency" "text", "p_object_id" "text", "p_object_status" "text", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."refund_coin_transaction"("p_source_transaction_id" "uuid", "p_reason" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_source public.coin_transactions%ROWTYPE;
  v_existing public.coin_transactions%ROWTYPE;
  v_balance integer;
  v_new_balance integer;
  v_amount integer;
  v_refund_key text;
  v_legacy_key text;
  v_legacy_count integer;
  v_lesson_application_id uuid;
BEGIN
  IF p_source_transaction_id IS NULL OR NULLIF(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION '返金元取引または理由が指定されていません';
  END IF;

  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT * INTO v_source
  FROM public.coin_transactions
  WHERE id = p_source_transaction_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION '返金元取引が見つかりません'; END IF;
  IF v_source.amount >= 0 OR v_source.transaction_type NOT IN (
    'match_fee','facility_reward_fee','lesson_match_fee','direct_invite_fee',
    'event_participation_fee','rental_match_fee'
  ) THEN
    RAISE EXCEPTION 'この取引種別・金額は返金対象ではありません';
  END IF;
  IF v_source.transaction_type = 'direct_invite_fee'
     AND (v_source.application_id IS NULL OR v_source.request_id IS NULL
       OR v_source.idempotency_key NOT LIKE 'direct_invite_fee:%') THEN
    RAISE EXCEPTION '直接依頼手数料の元取引参照が不足しています';
  END IF;
  IF v_source.transaction_type = 'facility_reward_fee'
     AND v_source.idempotency_key NOT LIKE 'performance_reward_fee_match:%' THEN
    RAISE EXCEPTION '施設報酬手数料の元取引キーが一致しません';
  END IF;
  IF v_source.transaction_type = 'match_fee'
     AND NOT (v_source.idempotency_key LIKE 'match_fee:%'
       OR v_source.idempotency_key LIKE 'event_match_fee:%'
       OR v_source.idempotency_key LIKE 'event_match_transaction_fee:%') THEN
    RAISE EXCEPTION 'マッチング手数料の元取引キーが一致しません';
  END IF;

  IF v_source.transaction_type = 'lesson_match_fee' THEN
    SELECT s.lesson_application_id INTO v_lesson_application_id
    FROM public.lesson_fee_snapshots s
    WHERE s.coin_transaction_id = v_source.id;
    IF v_lesson_application_id IS NULL
       OR v_source.idempotency_key IS DISTINCT FROM 'lesson_match_fee:' || v_lesson_application_id::text THEN
      RAISE EXCEPTION 'レッスン手数料のsnapshotと元取引が一致しません';
    END IF;
  END IF;

  v_refund_key := 'refund_source:' || v_source.id::text;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_refund_key, 0));

  SELECT * INTO v_existing
  FROM public.coin_transactions
  WHERE source_transaction_id = v_source.id
     OR idempotency_key = v_refund_key
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.source_transaction_id IS DISTINCT FROM v_source.id
       OR v_existing.user_id IS DISTINCT FROM v_source.user_id
       OR v_existing.amount IS DISTINCT FROM -v_source.amount
       OR v_existing.transaction_type IS DISTINCT FROM 'admin_adjustment'
       OR v_existing.request_id IS DISTINCT FROM v_source.request_id
       OR v_existing.application_id IS DISTINCT FROM v_source.application_id
       OR v_existing.match_id IS DISTINCT FROM v_source.match_id
       OR v_existing.band_id IS DISTINCT FROM v_source.band_id
       OR v_existing.lesson_application_id IS DISTINCT FROM v_lesson_application_id THEN
      RAISE EXCEPTION '既存の返金履歴が元取引と一致しません';
    END IF;
    RETURN jsonb_build_object('success',true,'alreadyRefunded',true,
      'refundAmount',-v_source.amount,'refundTransactionId',v_existing.id);
  END IF;

  -- Map historical refund keys so old refunds are linked rather than paid twice.
  v_legacy_key := CASE
    WHEN v_source.idempotency_key LIKE 'direct_invite_fee:%'
      THEN 'direct_invite_refund:' || COALESCE(v_source.application_id::text,'')
    WHEN v_source.idempotency_key LIKE 'event_match_transaction_fee:%'
      THEN 'event_match_transaction_refund:' || COALESCE(v_source.match_id::text,'')
    WHEN v_source.idempotency_key LIKE 'performance_reward_fee_match:%'
      THEN 'performance_reward_fee_refund:' || COALESCE(v_source.match_id::text,'')
    WHEN v_source.idempotency_key LIKE 'lesson_match_fee:%'
      THEN 'lesson_match_fee_refund:' || COALESCE(v_lesson_application_id::text,'')
    WHEN v_source.idempotency_key LIKE 'event_match_fee:%'
      THEN 'event_match_refund:' || COALESCE(v_source.request_id::text,'')
    WHEN v_source.transaction_type = 'event_participation_fee'
      THEN 'event_participation_refund:' || COALESCE(v_source.match_id::text,'')
    WHEN v_source.transaction_type = 'rental_match_fee'
      THEN 'rental_match_refund:' || COALESCE(v_source.match_id::text,'')
    WHEN v_source.transaction_type = 'match_fee' AND v_source.match_id IS NOT NULL
      AND EXISTS (SELECT 1 FROM public.applications a
        WHERE a.id=v_source.application_id AND a.source='facility_invite')
      THEN 'direct_invite_match_refund:' || v_source.match_id::text
    WHEN v_source.transaction_type = 'match_fee' AND v_source.match_id IS NOT NULL
      THEN 'match_fee_refund:' || v_source.match_id::text
    ELSE NULL
  END;

  IF v_legacy_key IS NOT NULL THEN
    SELECT count(*)::integer INTO v_legacy_count
    FROM public.coin_transactions
    WHERE idempotency_key = v_legacy_key;
    IF v_legacy_count > 1 THEN
      RAISE EXCEPTION '旧返金キーが重複しているため自動リンクできません: %', v_legacy_key;
    ELSIF v_legacy_count = 1 THEN
      SELECT * INTO v_existing
      FROM public.coin_transactions
      WHERE idempotency_key = v_legacy_key
      FOR UPDATE;
      IF v_existing.user_id IS DISTINCT FROM v_source.user_id
         OR v_existing.amount IS DISTINCT FROM -v_source.amount
         OR v_existing.transaction_type IS DISTINCT FROM 'admin_adjustment'
         OR v_existing.request_id IS DISTINCT FROM v_source.request_id
         OR v_existing.application_id IS DISTINCT FROM v_source.application_id
         OR v_existing.match_id IS DISTINCT FROM v_source.match_id
         OR v_existing.band_id IS DISTINCT FROM v_source.band_id
         OR v_existing.lesson_application_id IS DISTINCT FROM v_lesson_application_id THEN
        RAISE EXCEPTION '旧返金履歴が元取引と一致しません: %', v_legacy_key;
      END IF;
      UPDATE public.coin_transactions
      SET source_transaction_id = v_source.id,
          lesson_application_id = COALESCE(lesson_application_id, v_lesson_application_id)
      WHERE id = v_existing.id;
      RETURN jsonb_build_object('success',true,'alreadyRefunded',true,
        'refundAmount',-v_source.amount,'refundTransactionId',v_existing.id,'linkedLegacy',true);
    END IF;
  END IF;

  v_amount := -v_source.amount;
  UPDATE public.users
  SET coin_balance = COALESCE(coin_balance,0) + v_amount
  WHERE id = v_source.user_id
  RETURNING coin_balance INTO v_new_balance;
  IF NOT FOUND THEN RAISE EXCEPTION '元の支払者ユーザーが見つかりません'; END IF;

  INSERT INTO public.coin_transactions (
    user_id, amount, transaction_type, description, balance_after,
    request_id, application_id, match_id, band_id, lesson_application_id,
    created_by_user_id, idempotency_key, source_transaction_id
  ) VALUES (
    v_source.user_id, v_amount, 'admin_adjustment',
    left(p_reason, 250) || '（元取引 ' || v_source.id::text || '）',
    v_new_balance, v_source.request_id, v_source.application_id,
    v_source.match_id, v_source.band_id, v_lesson_application_id,
    v_source.user_id, v_refund_key, v_source.id
  ) RETURNING * INTO v_existing;

  RETURN jsonb_build_object('success',true,'alreadyRefunded',false,
    'refundAmount',v_amount,'balanceAfter',v_new_balance,
    'refundTransactionId',v_existing.id);
END;
$$;


ALTER FUNCTION "public"."refund_coin_transaction"("p_source_transaction_id" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_completion_dispute"("p_match_id" "uuid", "p_disputed_by" "text", "p_reason" "text", "p_user_id" "uuid") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_match public.matches%ROWTYPE;
  v_case_id uuid;
  v_disputed_at timestamptz := now();
  v_performer_id uuid;
  v_facility_id uuid;
  v_is_authorized boolean := false;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 入力検証
  IF p_disputed_by NOT IN ('facility', 'performer') THEN
    RAISE EXCEPTION 'Invalid dispute side';
  END IF;

  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required';
  END IF;

  IF p_reason IS NULL OR length(trim(p_reason)) = 0
     OR length(trim(p_reason)) > 1000 THEN
    RAISE EXCEPTION 'Invalid dispute reason';
  END IF;

  -- 対象マッチングをロック
  SELECT *
  INTO v_match
  FROM public.matches
  WHERE id = p_match_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Match not found';
  END IF;

  -- 施設側の本人確認
  IF p_disputed_by = 'facility' THEN
    SELECT EXISTS (
      SELECT 1
      FROM public.performance_requests pr
      INNER JOIN public.facilities f
        ON f.id = pr.facility_id
      WHERE pr.id = v_match.request_id
        AND f.user_id = p_user_id
    )
    INTO v_is_authorized;

  -- 演奏者側の本人確認
  ELSIF p_disputed_by = 'performer' THEN
    IF v_match.band_id IS NOT NULL THEN
      -- バンドの場合は有効なリーダーのみ
      SELECT EXISTS (
        SELECT 1
        FROM public.performers p
        INNER JOIN public.band_members bm
          ON bm.performer_id = p.id
        WHERE p.user_id = p_user_id
          AND bm.band_id = v_match.band_id
          AND bm.role = 'leader'
          AND bm.status = 'active'
      )
      INTO v_is_authorized;
    ELSE
      -- 個人演奏者本人のみ
      SELECT EXISTS (
        SELECT 1
        FROM public.performers p
        WHERE p.id = v_match.performer_id
          AND p.user_id = p_user_id
      )
      INTO v_is_authorized;
    END IF;
  END IF;

  IF NOT v_is_authorized THEN
    RAISE EXCEPTION 'Not authorized to dispute this match';
  END IF;

  IF v_match.status <> 'active' THEN
    RAISE EXCEPTION 'Match is not active';
  END IF;

  IF v_match.performance_status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'Performance is already completed or cancelled';
  END IF;

  IF v_match.completion_disputed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Dispute already exists';
  END IF;

  -- 申し立てを登録
  UPDATE public.matches
  SET
    completion_disputed_at = v_disputed_at,
    completion_disputed_by = p_disputed_by,
    completion_dispute_reason = trim(p_reason)
  WHERE id = p_match_id;

  -- 管理者対応案件を作成
  INSERT INTO public.completion_dispute_admin_cases (
    match_id,
    status,
    dispute_reason,
    disputed_by,
    disputed_at
  )
  VALUES (
    p_match_id,
    'in_progress',
    trim(p_reason),
    p_disputed_by,
    v_disputed_at
  )
  RETURNING id INTO v_case_id;

  -- 受付履歴を記録
  INSERT INTO public.completion_dispute_admin_actions (
    case_id,
    admin_line_user_id,
    action_type,
    note
  )
  VALUES (
    v_case_id,
    'system',
    'started',
    '異議申し立てを受け付けました。'
  );

  RETURN v_case_id;
END;
$$;


ALTER FUNCTION "public"."register_completion_dispute"("p_match_id" "uuid", "p_disputed_by" "text", "p_reason" "text", "p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_direct_invitation_with_refund"("p_application_id" "uuid", "p_performer_id" "uuid") RETURNS TABLE("success" boolean, "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request_id uuid;
  v_facility_user_id uuid;
  v_request_status text;
  v_app public.applications%ROWTYPE;
  v_fee public.coin_transactions%ROWTYPE;
  v_refund jsonb;
  v_balance integer;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT a.request_id INTO v_request_id
  FROM public.applications a
  WHERE a.id=p_application_id AND a.performer_id=p_performer_id AND a.source='facility_invite';
  IF NOT FOUND THEN RETURN QUERY SELECT false,NULL::integer,'直接依頼が見つかりません'::text; RETURN; END IF;
  SELECT pr.status,f.user_id INTO v_request_status,v_facility_user_id
  FROM public.performance_requests pr JOIN public.facilities f ON f.id=pr.facility_id
  WHERE pr.id=v_request_id FOR UPDATE OF pr;
  IF NOT FOUND OR v_facility_user_id IS NULL THEN
    RETURN QUERY SELECT false,NULL::integer,'案件または施設ユーザーが見つかりません'::text; RETURN;
  END IF;
  IF v_request_status IS DISTINCT FROM 'open' THEN
    RETURN QUERY SELECT false,NULL::integer,'この案件はすでに締め切られています'::text; RETURN;
  END IF;
  SELECT * INTO v_app FROM public.applications
  WHERE id=p_application_id AND request_id=v_request_id FOR UPDATE;
  IF NOT FOUND OR v_app.performer_id IS DISTINCT FROM p_performer_id OR v_app.source IS DISTINCT FROM 'facility_invite' THEN
    RETURN QUERY SELECT false,NULL::integer,'直接依頼が見つかりません'::text; RETURN;
  END IF;
  IF v_app.status NOT IN ('pending','rejected') THEN
    RETURN QUERY SELECT false,NULL::integer,'この依頼は辞退できない状態です'::text; RETURN;
  END IF;
  SELECT * INTO v_fee FROM public.coin_transactions ct
  WHERE ct.idempotency_key='direct_invite_fee:'||v_request_id::text||':'||p_performer_id::text
    AND ct.transaction_type='direct_invite_fee' AND ct.amount<0
    AND ct.user_id=v_facility_user_id AND ct.request_id=v_request_id
    AND ct.application_id=p_application_id
  FOR UPDATE;
  UPDATE public.applications SET status='rejected' WHERE id=v_app.id AND status='pending';
  IF v_fee.id IS NOT NULL THEN
    v_refund := public.refund_coin_transaction(v_fee.id,'直接依頼の辞退');
    v_balance := NULLIF(v_refund->>'balanceAfter','')::integer;
  END IF;
  IF v_balance IS NULL THEN SELECT u.coin_balance INTO v_balance FROM public.users u WHERE u.id=v_facility_user_id; END IF;
  RETURN QUERY SELECT true,v_balance,NULL::text;
END;
$$;


ALTER FUNCTION "public"."reject_direct_invitation_with_refund"("p_application_id" "uuid", "p_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."reject_direct_invitation_with_refund_for_withdrawal"("p_application_id" "uuid", "p_performer_id" "uuid") RETURNS TABLE("success" boolean, "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_request_id uuid;
  v_facility_user_id uuid;
  v_app public.applications%ROWTYPE;
  v_fee public.coin_transactions%ROWTYPE;
  v_refund jsonb;
  v_balance integer;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  SELECT a.request_id INTO v_request_id
  FROM public.applications a
  WHERE a.id=p_application_id AND a.performer_id=p_performer_id AND a.source='facility_invite';
  IF NOT FOUND THEN RETURN QUERY SELECT false,NULL::integer,'直接依頼が見つかりません'::text; RETURN; END IF;
  SELECT f.user_id INTO v_facility_user_id
  FROM public.performance_requests pr JOIN public.facilities f ON f.id=pr.facility_id
  WHERE pr.id=v_request_id FOR UPDATE OF pr;
  IF NOT FOUND OR v_facility_user_id IS NULL THEN
    RETURN QUERY SELECT false,NULL::integer,'案件または施設ユーザーが見つかりません'::text; RETURN;
  END IF;
  SELECT * INTO v_app FROM public.applications
  WHERE id=p_application_id AND request_id=v_request_id FOR UPDATE;
  IF NOT FOUND OR v_app.performer_id IS DISTINCT FROM p_performer_id OR v_app.source IS DISTINCT FROM 'facility_invite' THEN
    RETURN QUERY SELECT false,NULL::integer,'直接依頼が見つかりません'::text; RETURN;
  END IF;
  IF v_app.status NOT IN ('pending','rejected') THEN
    RETURN QUERY SELECT false,NULL::integer,'この依頼は返金対象の状態ではありません'::text; RETURN;
  END IF;
  SELECT * INTO v_fee FROM public.coin_transactions ct
  WHERE ct.idempotency_key='direct_invite_fee:'||v_request_id::text||':'||p_performer_id::text
    AND ct.transaction_type='direct_invite_fee' AND ct.amount<0
    AND ct.user_id=v_facility_user_id AND ct.request_id=v_request_id
    AND ct.application_id=p_application_id
  FOR UPDATE;
  UPDATE public.applications SET status='rejected' WHERE id=v_app.id AND status='pending';
  IF v_fee.id IS NOT NULL THEN
    v_refund := public.refund_coin_transaction(v_fee.id,'退会に伴う未成立直接依頼の返金');
    v_balance := NULLIF(v_refund->>'balanceAfter','')::integer;
  END IF;
  IF v_balance IS NULL THEN SELECT u.coin_balance INTO v_balance FROM public.users u WHERE u.id=v_facility_user_id; END IF;
  RETURN QUERY SELECT true,v_balance,NULL::text;
END;
$$;


ALTER FUNCTION "public"."reject_direct_invitation_with_refund_for_withdrawal"("p_application_id" "uuid", "p_performer_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."respond_to_band_invitation"("p_invitation_id" "uuid", "p_performer_id" "uuid", "p_decision" "text") RETURNS TABLE("invitation_id" "uuid", "band_id" "uuid", "status" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
#variable_conflict use_column
DECLARE
  invitation_row public.band_invitations%ROWTYPE;
  v_prelock_band_id uuid;
  v_band_status text;
  v_user_id uuid;
  v_account_status text;
  v_user_type text;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_invitation_id IS NULL OR p_performer_id IS NULL THEN
    RAISE EXCEPTION 'invalid_input';
  END IF;

  IF p_decision IS NULL
     OR p_decision NOT IN ('accepted', 'rejected') THEN
    RAISE EXCEPTION 'invalid_decision';
  END IF;

  -- ① 招待されたperformerのユーザー行を特定
  SELECT p.user_id
  INTO v_user_id
  FROM public.performers AS p
  WHERE p.id = p_performer_id;

  IF NOT FOUND OR v_user_id IS NULL THEN
    RAISE EXCEPTION 'performer_not_found';
  END IF;

  -- ② ユーザー行を先にロック（退会処理と順序を統一）
  SELECT u.account_status, u.user_type
  INTO v_account_status, v_user_type
  FROM public.users AS u
  WHERE u.id = v_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'user_not_found';
  END IF;

  IF v_account_status <> 'active' THEN
    RAISE EXCEPTION 'account_not_active';
  END IF;

  IF v_user_type <> 'performer' THEN
    RAISE EXCEPTION 'not_performer_account';
  END IF;

  -- ③ 招待のband_idを先に取得（ロックなし）
  SELECT bi.band_id
  INTO v_prelock_band_id
  FROM public.band_invitations AS bi
  WHERE bi.id = p_invitation_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invitation_not_found';
  END IF;

  -- ④ バンドをロック
  SELECT b.status
  INTO v_band_status
  FROM public.bands AS b
  WHERE b.id = v_prelock_band_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'band_not_found';
  END IF;

  -- ⑤ 招待をロック
  SELECT bi.*
  INTO invitation_row
  FROM public.band_invitations AS bi
  WHERE bi.id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'invitation_not_found';
  END IF;

  IF invitation_row.band_id IS DISTINCT FROM v_prelock_band_id THEN
    RAISE EXCEPTION 'invitation_updated';
  END IF;

  -- 招待された本人だけが回答できる
  IF invitation_row.invitee_performer_id <> p_performer_id THEN
    RAISE EXCEPTION 'not_invitee';
  END IF;

  IF invitation_row.status <> 'pending' THEN
    RAISE EXCEPTION 'invitation_not_pending';
  END IF;

  IF p_decision = 'accepted' THEN
    IF v_band_status <> 'active' THEN
      RAISE EXCEPTION 'band_not_active';
    END IF;

    INSERT INTO public.band_members AS bm (
      band_id,
      performer_id,
      role,
      status,
      joined_at
    )
    VALUES (
      invitation_row.band_id,
      p_performer_id,
      'member',
      'active',
      now()
    )
    ON CONFLICT (band_id, performer_id)
    DO UPDATE SET
      role = 'member',
      status = 'active',
      joined_at = now();
  END IF;

  UPDATE public.band_invitations AS bi
  SET
    status = p_decision,
    responded_at = now()
  WHERE bi.id = invitation_row.id;

  RETURN QUERY
  SELECT
    invitation_row.id,
    invitation_row.band_id,
    p_decision;
END;
$$;


ALTER FUNCTION "public"."respond_to_band_invitation"("p_invitation_id" "uuid", "p_performer_id" "uuid", "p_decision" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."retry_line_notification_outbox"("p_id" "uuid", "p_error" "text" DEFAULT NULL::"text") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_count integer;
BEGIN
  UPDATE public.line_notification_outbox
  SET status = CASE WHEN attempt_count >= 8 THEN 'failed' ELSE 'pending' END,
      available_at = now() + make_interval(secs => LEAST(3600, (30 * power(2, LEAST(attempt_count, 7)))::integer)),
      locked_at = NULL,
      last_error = left(COALESCE(p_error, 'LINE push failed'), 500)
  WHERE id = p_id AND status = 'processing';
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count = 1;
END;
$$;


ALTER FUNCTION "public"."retry_line_notification_outbox"("p_id" "uuid", "p_error" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_initial_coin_balance"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public', 'pg_temp'
    AS $$
DECLARE
  v_line_hash text;
  v_inserted_count integer;
BEGIN
  v_line_hash := encode(
    public.digest(NEW.line_user_id, 'sha256'),
    'hex'
  );

  -- 初めて登録するLINE IDの履歴を作成
  INSERT INTO public.line_registration_history (
    line_user_id_hash,
    first_registered_at,
    last_registered_at,
    registration_count
  )
  VALUES (
    v_line_hash,
    now(),
    now(),
    1
  )
  ON CONFLICT (line_user_id_hash) DO NOTHING;

  GET DIAGNOSTICS v_inserted_count = ROW_COUNT;

  IF v_inserted_count = 1 THEN
    -- 初回登録のみ初期コインを付与
    IF NEW.user_type = 'performer' THEN
      NEW.coin_balance := 100;
    ELSIF NEW.user_type = 'facility' THEN
      NEW.coin_balance := 300;
    ELSE
      NEW.coin_balance := 0;
    END IF;
  ELSE
    -- 過去に登録履歴がある場合は再付与しない
    NEW.coin_balance := 0;

    UPDATE public.line_registration_history
    SET
      last_registered_at = now(),
      registration_count = registration_count + 1,
      updated_at = now()
    WHERE line_user_id_hash = v_line_hash;
  END IF;

  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_initial_coin_balance"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."spend_coins"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid" DEFAULT NULL::"uuid", "p_application_id" "uuid" DEFAULT NULL::"uuid", "p_match_id" "uuid" DEFAULT NULL::"uuid") RETURNS TABLE("success" boolean, "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_effective_amount integer;
  v_existing public.coin_transactions%ROWTYPE;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  v_effective_amount :=
    public.configured_coin_fee(p_transaction_type, p_amount);

  IF p_user_id IS NULL
     OR p_amount IS NULL
     OR v_effective_amount IS NULL
     OR v_effective_amount <= 0
     OR p_idempotency_key IS NULL
     OR btrim(p_idempotency_key) = '' THEN
    RETURN QUERY SELECT
      false,
      NULL::integer,
      'コイン消費の指定が正しくありません'::text;
    RETURN;
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended(p_idempotency_key, 0)
  );

  -- レート変更後のリトライも、過去の取引額を変えずに扱う
  SELECT ct.*
  INTO v_existing
  FROM public.coin_transactions AS ct
  WHERE ct.idempotency_key = p_idempotency_key
  LIMIT 1;

  IF FOUND THEN
    IF v_existing.user_id IS DISTINCT FROM p_user_id
       OR v_existing.transaction_type IS DISTINCT FROM p_transaction_type
       OR v_existing.request_id IS DISTINCT FROM p_request_id
       OR v_existing.application_id IS DISTINCT FROM p_application_id
       OR v_existing.match_id IS DISTINCT FROM p_match_id
       OR (
         p_transaction_type NOT IN (
           'application_fee',
           'direct_invite_fee',
           'match_fee'
         )
         AND v_existing.amount IS DISTINCT FROM -p_amount
       ) THEN
      RETURN QUERY SELECT
        false,
        NULL::integer,
        '冪等キーが別の取引です。二重処理を防ぐため中止しました'::text;
      RETURN;
    END IF;

    RETURN QUERY SELECT
      true,
      v_existing.balance_after,
      NULL::text;
    RETURN;
  END IF;

  -- レートを適用した額で従来の残高検証・消費・履歴記録を行う
  RETURN QUERY
  SELECT
    result.success,
    result.balance_after,
    result.error_message
  FROM public.spend_coins_legacy(
    p_user_id,
    v_effective_amount,
    p_transaction_type,
    p_description,
    p_idempotency_key,
    p_request_id,
    p_application_id,
    p_match_id
  ) AS result;

  RETURN;
END;
$$;


ALTER FUNCTION "public"."spend_coins"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."spend_coins_legacy"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid" DEFAULT NULL::"uuid", "p_application_id" "uuid" DEFAULT NULL::"uuid", "p_match_id" "uuid" DEFAULT NULL::"uuid") RETURNS TABLE("success" boolean, "balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_current_balance integer;
  v_new_balance integer;
  v_existing public.coin_transactions%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_user_id IS NULL OR p_amount IS NULL OR p_amount <= 0
     OR p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' THEN
    RETURN QUERY SELECT false, NULL::integer, 'コイン消費の指定が正しくありません'::text;
    RETURN;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_idempotency_key, 0));

  SELECT ct.* INTO v_existing
  FROM public.coin_transactions ct
  WHERE ct.idempotency_key = p_idempotency_key
  LIMIT 1;

  IF FOUND THEN
    IF v_existing.user_id IS DISTINCT FROM p_user_id
       OR v_existing.amount IS DISTINCT FROM -p_amount
       OR v_existing.transaction_type IS DISTINCT FROM p_transaction_type
       OR v_existing.request_id IS DISTINCT FROM p_request_id THEN
      RETURN QUERY SELECT false, NULL::integer,
        '冪等キーが別の取引です。二重処理を防ぐため中止しました'::text;
      RETURN;
    END IF;
    RETURN QUERY SELECT true, v_existing.balance_after, NULL::text;
    RETURN;
  END IF;

  SELECT u.coin_balance INTO v_current_balance
  FROM public.users u
  WHERE u.id = p_user_id
  FOR UPDATE;

  IF NOT FOUND OR v_current_balance IS NULL THEN
    RETURN QUERY SELECT false, NULL::integer,
      'ユーザーが見つからないか、残高を取得できません'::text;
    RETURN;
  END IF;

  IF v_current_balance < 0 THEN
    RETURN QUERY SELECT false, v_current_balance,
      'コイン残高がマイナスのため、新しい取引はできません。コインを補充してください'::text;
    RETURN;
  END IF;

  IF v_current_balance < p_amount THEN
    RETURN QUERY SELECT false, v_current_balance,
      'コイン残高が不足しています'::text;
    RETURN;
  END IF;

  v_new_balance := v_current_balance - p_amount;
  UPDATE public.users SET coin_balance = v_new_balance WHERE id = p_user_id;

  INSERT INTO public.coin_transactions (
    user_id, amount, transaction_type, description, balance_after,
    request_id, application_id, match_id, created_by_user_id, idempotency_key
  ) VALUES (
    p_user_id, -p_amount, p_transaction_type, p_description, v_new_balance,
    p_request_id, p_application_id, p_match_id, p_user_id, p_idempotency_key
  );

  RETURN QUERY SELECT true, v_new_balance, NULL::text;
END;
$$;


ALTER FUNCTION "public"."spend_coins_legacy"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."submit_band_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_payload_hash text;
  v_existing public.idempotency_operations%ROWTYPE;
  v_result jsonb;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_operation_id IS NULL OR p_user_id IS NULL
     OR p_performer_id IS NULL OR p_band_id IS NULL OR p_request_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_message', '応募情報が正しくありません', 'is_replay', false);
  END IF;

  v_payload_hash := md5(jsonb_build_object(
    'performer_id', p_performer_id,
    'band_id', p_band_id,
    'request_id', p_request_id,
    'message', COALESCE(p_message, '')
  )::text);

  PERFORM pg_advisory_xact_lock(hashtextextended('application-operation:' || p_operation_id::text, 0));

  SELECT * INTO v_existing
  FROM public.idempotency_operations
  WHERE operation_id = p_operation_id
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.actor_user_id IS DISTINCT FROM p_user_id
       OR v_existing.operation_type IS DISTINCT FROM 'band_application'
       OR v_existing.payload_hash IS DISTINCT FROM v_payload_hash THEN
      RETURN jsonb_build_object('success', false, 'error_message', 'IDEMPOTENCY_CONFLICT', 'is_replay', false);
    END IF;
    RETURN v_existing.result || jsonb_build_object('is_replay', true);
  END IF;

  SELECT to_jsonb(r) INTO v_result
  FROM public.apply_to_performance_request_as_band(
    p_user_id, p_performer_id, p_band_id, p_request_id, p_message
  ) AS r;

  IF v_result IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_message', 'バンド応募処理結果を取得できませんでした', 'is_replay', false);
  END IF;

  v_result := v_result || jsonb_build_object('is_replay', false);

  IF COALESCE((v_result->>'success')::boolean, false) THEN
    INSERT INTO public.idempotency_operations(
      operation_id, actor_user_id, operation_type, payload_hash, result
    ) VALUES (
      p_operation_id, p_user_id, 'band_application', v_payload_hash, v_result
    );
  END IF;

  RETURN v_result;
END;
$$;


ALTER FUNCTION "public"."submit_band_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."submit_personal_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_payload_hash text;
  v_existing public.idempotency_operations%ROWTYPE;
  v_result jsonb;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_operation_id IS NULL OR p_user_id IS NULL
     OR p_request_id IS NULL OR p_performer_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_message', '応募情報が正しくありません', 'is_replay', false);
  END IF;

  v_payload_hash := md5(jsonb_build_object(
    'request_id', p_request_id,
    'performer_id', p_performer_id,
    'message', COALESCE(p_message, '')
  )::text);

  PERFORM pg_advisory_xact_lock(hashtextextended('application-operation:' || p_operation_id::text, 0));

  SELECT * INTO v_existing
  FROM public.idempotency_operations
  WHERE operation_id = p_operation_id
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.actor_user_id IS DISTINCT FROM p_user_id
       OR v_existing.operation_type IS DISTINCT FROM 'personal_application'
       OR v_existing.payload_hash IS DISTINCT FROM v_payload_hash THEN
      RETURN jsonb_build_object('success', false, 'error_message', 'IDEMPOTENCY_CONFLICT', 'is_replay', false);
    END IF;
    RETURN v_existing.result || jsonb_build_object('is_replay', true);
  END IF;

  SELECT to_jsonb(r) INTO v_result
  FROM public.apply_to_performance_request(
    p_user_id, p_request_id, p_performer_id, p_message, p_operation_id
  ) AS r;

  IF v_result IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_message', '応募処理結果を取得できませんでした', 'is_replay', false);
  END IF;

  v_result := v_result || jsonb_build_object('is_replay', false);

  -- Cache only successful mutations. Business rejections may be retried after state changes.
  IF COALESCE((v_result->>'success')::boolean, false) THEN
    INSERT INTO public.idempotency_operations(
      operation_id, actor_user_id, operation_type, payload_hash, result
    ) VALUES (
      p_operation_id, p_user_id, 'personal_application', v_payload_hash, v_result
    );
  END IF;

  RETURN v_result;
END;
$$;


ALTER FUNCTION "public"."submit_personal_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."transfer_band_coins"("p_band_id" "uuid", "p_sender_user_id" "uuid", "p_recipient_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_idempotency_key" "text") RETURNS TABLE("success" boolean, "sender_balance_after" integer, "recipient_balance_after" integer, "error_message" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_band_status text;
  v_sender_performer_id uuid;
  v_recipient_performer_id uuid;

  v_sender_balance integer;
  v_recipient_balance integer;

  v_new_sender_balance bigint;
  v_new_recipient_balance bigint;

  v_sender_key text;
  v_recipient_key text;
  v_sender_description text;
  v_recipient_description text;

  v_sender_tx public.coin_transactions%ROWTYPE;
  v_recipient_tx public.coin_transactions%ROWTYPE;

  v_has_sender boolean := false;
  v_has_recipient boolean := false;
BEGIN
  -- Global transaction gate: acquired before any row/advisory locks.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  -- 入力チェック
  IF p_band_id IS NULL
     OR p_sender_user_id IS NULL
     OR p_recipient_user_id IS NULL
     OR p_sender_user_id = p_recipient_user_id
     OR p_amount IS NULL
     OR p_amount <= 0
     OR p_description IS NULL
     OR btrim(p_description) = ''
     OR char_length(btrim(p_description)) > 100
     OR p_idempotency_key IS NULL
     OR btrim(p_idempotency_key) = ''
     OR char_length(p_idempotency_key) > 200
  THEN
    RETURN QUERY
    SELECT
      false, NULL::integer, NULL::integer,
      '送金内容が正しくありません'::text;
    RETURN;
  END IF;

  v_sender_description :=
    'バンド内送金（送信）: ' || btrim(p_description);

  v_recipient_description :=
    'バンド内送金（受信）: ' || btrim(p_description);

  v_sender_key :=
    'band_transfer:' || p_idempotency_key || ':sender';

  v_recipient_key :=
    'band_transfer:' || p_idempotency_key || ':recipient';

  -- 同じ送金リクエストの同時実行を防ぐ
  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'band_transfer:' || p_idempotency_key,
      0
    )
  );

  -- 再試行なら、既存の両履歴を確認する
  SELECT ct.*
  INTO v_sender_tx
  FROM public.coin_transactions ct
  WHERE ct.idempotency_key = v_sender_key;

  v_has_sender := FOUND;

  SELECT ct.*
  INTO v_recipient_tx
  FROM public.coin_transactions ct
  WHERE ct.idempotency_key = v_recipient_key;

  v_has_recipient := FOUND;

  IF v_has_sender OR v_has_recipient THEN
    -- 通常は両方同時に記録される。一方だけなら異常として停止
    IF NOT v_has_sender OR NOT v_has_recipient THEN
      RETURN QUERY
      SELECT
        false, NULL::integer, NULL::integer,
        '送金履歴に不整合があります。管理者にお問い合わせください'::text;
      RETURN;
    END IF;

    -- 同じキーが別の送金内容に使われていないか確認
    IF v_sender_tx.user_id IS DISTINCT FROM p_sender_user_id
       OR v_sender_tx.amount IS DISTINCT FROM -p_amount
       OR v_sender_tx.transaction_type IS DISTINCT FROM 'band_transfer'
       OR v_sender_tx.description IS DISTINCT FROM v_sender_description
       OR v_sender_tx.band_id IS DISTINCT FROM p_band_id
       OR v_sender_tx.created_by_user_id IS DISTINCT FROM p_sender_user_id

       OR v_recipient_tx.user_id IS DISTINCT FROM p_recipient_user_id
       OR v_recipient_tx.amount IS DISTINCT FROM p_amount
       OR v_recipient_tx.transaction_type IS DISTINCT FROM 'band_transfer'
       OR v_recipient_tx.description IS DISTINCT FROM v_recipient_description
       OR v_recipient_tx.band_id IS DISTINCT FROM p_band_id
       OR v_recipient_tx.created_by_user_id IS DISTINCT FROM p_sender_user_id
    THEN
      RETURN QUERY
      SELECT
        false, NULL::integer, NULL::integer,
        '送金キーが別の取引に使用されています'::text;
      RETURN;
    END IF;

    -- 二重送金せず、前回の結果を返す
    RETURN QUERY
    SELECT
      true,
      v_sender_tx.balance_after,
      v_recipient_tx.balance_after,
      NULL::text;
    RETURN;
  END IF;

  -- バンドが活動中であることを確認
  SELECT b.status
  INTO v_band_status
  FROM public.bands b
  WHERE b.id = p_band_id
  FOR SHARE;

  IF NOT FOUND OR v_band_status IS DISTINCT FROM 'active' THEN
    RETURN QUERY
    SELECT
      false, NULL::integer, NULL::integer,
      'このバンドは現在活動していません'::text;
    RETURN;
  END IF;

  -- 送金元が現在のアクティブメンバーか確認
  SELECT p.id
  INTO v_sender_performer_id
  FROM public.band_members bm
  JOIN public.performers p
    ON p.id = bm.performer_id
  WHERE bm.band_id = p_band_id
    AND p.user_id = p_sender_user_id
    AND bm.status = 'active'
  FOR SHARE OF bm;

  IF NOT FOUND THEN
    RETURN QUERY
    SELECT
      false, NULL::integer, NULL::integer,
      '送金元はこのバンドのアクティブメンバーではありません'::text;
    RETURN;
  END IF;

  -- 送金先も同じバンドのアクティブメンバーか確認
  SELECT p.id
  INTO v_recipient_performer_id
  FROM public.band_members bm
  JOIN public.performers p
    ON p.id = bm.performer_id
  WHERE bm.band_id = p_band_id
    AND p.user_id = p_recipient_user_id
    AND bm.status = 'active'
  FOR SHARE OF bm;

  IF NOT FOUND THEN
    RETURN QUERY
    SELECT
      false, NULL::integer, NULL::integer,
      '送金先はこのバンドのアクティブメンバーではありません'::text;
    RETURN;
  END IF;

  -- Both transfer participants must still have active user accounts.
  IF NOT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = p_sender_user_id AND u.account_status = 'active'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = p_recipient_user_id AND u.account_status = 'active'
  ) THEN
    RETURN QUERY SELECT false, NULL::integer, NULL::integer,
      '送金元・送金先の双方に有効なアカウントが必要です'::text;
    RETURN;
  END IF;

  -- 2人の残高をUUID順にロックし、同時送金の競合を軽減
  IF p_sender_user_id < p_recipient_user_id THEN
    SELECT u.coin_balance
    INTO v_sender_balance
    FROM public.users u
    WHERE u.id = p_sender_user_id
    FOR UPDATE;

    SELECT u.coin_balance
    INTO v_recipient_balance
    FROM public.users u
    WHERE u.id = p_recipient_user_id
    FOR UPDATE;
  ELSE
    SELECT u.coin_balance
    INTO v_recipient_balance
    FROM public.users u
    WHERE u.id = p_recipient_user_id
    FOR UPDATE;

    SELECT u.coin_balance
    INTO v_sender_balance
    FROM public.users u
    WHERE u.id = p_sender_user_id
    FOR UPDATE;
  END IF;

  IF v_sender_balance IS NULL OR v_recipient_balance IS NULL THEN
    RETURN QUERY
    SELECT
      false, v_sender_balance, v_recipient_balance,
      '送金元または送金先の残高を取得できません'::text;
    RETURN;
  END IF;

  -- 仮押さえは行わないため、現在残高のみで送金可否を判定
  IF v_sender_balance < 0
     OR v_sender_balance::bigint < p_amount::bigint
  THEN
    RETURN QUERY
    SELECT
      false, v_sender_balance, v_recipient_balance,
      '送金可能なコインが不足しています'::text;
    RETURN;
  END IF;

  v_new_sender_balance :=
    v_sender_balance::bigint - p_amount::bigint;

  v_new_recipient_balance :=
    v_recipient_balance::bigint + p_amount::bigint;

  -- 受取側のinteger上限を超えないか確認
  IF v_new_recipient_balance > 2147483647 THEN
    RETURN QUERY
    SELECT
      false, v_sender_balance, v_recipient_balance,
      '送金先の残高が上限を超えます'::text;
    RETURN;
  END IF;

  -- 残高更新。後続の履歴記録に失敗した場合も全体がロールバックされる
  UPDATE public.users
  SET coin_balance = v_new_sender_balance::integer
  WHERE id = p_sender_user_id;

  UPDATE public.users
  SET coin_balance = v_new_recipient_balance::integer
  WHERE id = p_recipient_user_id;

  -- 送金元の履歴
  INSERT INTO public.coin_transactions (
    user_id,
    amount,
    transaction_type,
    description,
    balance_after,
    created_by_user_id,
    idempotency_key,
    band_id
  )
  VALUES (
    p_sender_user_id,
    -p_amount,
    'band_transfer',
    v_sender_description,
    v_new_sender_balance::integer,
    p_sender_user_id,
    v_sender_key,
    p_band_id
  );

  -- 送金先の履歴
  INSERT INTO public.coin_transactions (
    user_id,
    amount,
    transaction_type,
    description,
    balance_after,
    created_by_user_id,
    idempotency_key,
    band_id
  )
  VALUES (
    p_recipient_user_id,
    p_amount,
    'band_transfer',
    v_recipient_description,
    v_new_recipient_balance::integer,
    p_sender_user_id,
    v_recipient_key,
    p_band_id
  );

  RETURN QUERY
  SELECT
    true,
    v_new_sender_balance::integer,
    v_new_recipient_balance::integer,
    NULL::text;
END;
$$;


ALTER FUNCTION "public"."transfer_band_coins"("p_band_id" "uuid", "p_sender_user_id" "uuid", "p_recipient_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_idempotency_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_band_profile"("p_band_id" "uuid", "p_performer_id" "uuid", "p_name" "text", "p_description" "text" DEFAULT NULL::"text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user_id uuid;
  v_band public.bands%ROWTYPE;
BEGIN
  IF p_band_id IS NULL OR p_performer_id IS NULL
     OR p_name IS NULL OR char_length(btrim(p_name)) NOT BETWEEN 1 AND 100
     OR (p_description IS NOT NULL AND char_length(p_description) > 1000) THEN
    RETURN jsonb_build_object('success', false, 'error', 'バンド名または紹介文の入力内容が正しくありません');
  END IF;

  SELECT p.user_id INTO v_user_id
  FROM public.performers p
  WHERE p.id = p_performer_id;
  IF NOT FOUND OR v_user_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.users u WHERE u.id=v_user_id AND u.account_status='active'
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', '有効な演奏者アカウントが必要です');
  END IF;

  SELECT * INTO v_band
  FROM public.bands b
  WHERE b.id=p_band_id AND b.status='active'
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', '活動中のバンドが見つかりません');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.band_members bm
    WHERE bm.band_id=p_band_id AND bm.performer_id=p_performer_id
      AND bm.role='leader' AND bm.status='active'
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'バンド情報を編集できるのはリーダーだけです');
  END IF;

  UPDATE public.bands
  SET name=btrim(p_name),
      description=NULLIF(btrim(COALESCE(p_description,'')),''),
      updated_at=now()
  WHERE id=p_band_id;

  SELECT * INTO v_band FROM public.bands WHERE id=p_band_id;
  RETURN jsonb_build_object(
    'success', true,
    'band', jsonb_build_object('id',v_band.id,'name',v_band.name,'description',v_band.description)
  );
END;
$$;


ALTER FUNCTION "public"."update_band_profile"("p_band_id" "uuid", "p_performer_id" "uuid", "p_name" "text", "p_description" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_lesson_offer_with_levels"("p_offer_id" "uuid", "p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user_id uuid;
  v_status text;
  v_matched_count integer;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_offer_id IS NULL OR p_performer_id IS NULL OR p_title IS NULL OR btrim(p_title) = ''
     OR length(p_title) > 120 OR p_lesson_fee IS NULL OR p_lesson_fee < 0
     OR p_capacity IS NULL OR p_capacity < 1 OR p_capacity > 100
     OR p_target_levels IS NULL OR cardinality(p_target_levels) = 0
     OR EXISTS (SELECT 1 FROM unnest(p_target_levels) lv(level) WHERE lv.level NOT IN ('初心者','アマ','プロ')) THEN
    RETURN jsonb_build_object('success', false, 'error', '募集内容、料金、定員、対象ランクの指定が正しくありません');
  END IF;
  IF NOT (p_lesson_date IS NULL AND p_start_time IS NULL AND p_end_time IS NULL)
     AND (p_lesson_date IS NULL OR p_start_time IS NULL OR p_end_time IS NULL OR p_end_time <= p_start_time) THEN
    RETURN jsonb_build_object('success', false, 'error', '日時を設定する場合は日付・開始時間・終了時間が必要です');
  END IF;
  IF p_lesson_date IS NOT NULL
     AND p_lesson_date < (now() AT TIME ZONE 'Asia/Tokyo')::date THEN
    RETURN jsonb_build_object('success', false, 'error', '過去の日付ではレッスン募集を設定できません');
  END IF;

  SELECT p.user_id, lo.status INTO v_user_id, v_status
  FROM public.lesson_offers lo JOIN public.performers p ON p.id = lo.performer_id
  WHERE lo.id = p_offer_id AND lo.performer_id = p_performer_id
  FOR UPDATE OF lo;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', '募集が見つからないか、編集する権限がありません');
  END IF;
  IF v_status <> 'open' THEN
    RETURN jsonb_build_object('success', false, 'error', '募集中のレッスンのみ編集できます');
  END IF;

  SELECT COUNT(*)::integer INTO v_matched_count
  FROM public.lesson_applications WHERE lesson_offer_id = p_offer_id AND status = 'matched';
  IF v_matched_count > 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'マッチング成立後は募集条件を編集できません');
  END IF;
  IF p_capacity < v_matched_count THEN
    RETURN jsonb_build_object('success', false, 'error', format('定員は成立済み人数（%s人）以上にしてください', v_matched_count));
  END IF;

  UPDATE public.lesson_offers SET
    title = btrim(p_title),
    description = NULLIF(btrim(COALESCE(p_description, '')), ''),
    instruments = COALESCE(p_instruments, '{}'),
    genres = COALESCE(p_genres, '{}'),
    area = NULLIF(btrim(COALESCE(p_area, '')), ''),
    lesson_date = p_lesson_date,
    start_time = p_start_time,
    end_time = p_end_time,
    lesson_fee = p_lesson_fee,
    capacity = p_capacity,
    target_levels = ARRAY(SELECT DISTINCT lv.level FROM unnest(p_target_levels) lv(level) ORDER BY lv.level)
  WHERE id = p_offer_id;

  RETURN jsonb_build_object('success', true, 'message', '募集内容を更新しました');
END;
$$;


ALTER FUNCTION "public"."update_lesson_offer_with_levels"("p_offer_id" "uuid", "p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."withdraw_user_account"("p_line_user_id" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_user public.users%ROWTYPE;
  v_performer_id uuid;
  v_facility_id uuid;
  v_performer_name text;
  v_match record;
  v_cancel_result jsonb;
  v_match_notifications jsonb;
  v_notifications jsonb := '[]'::jsonb;
  v_refund_amount integer;
  v_cancelled_count integer := 0;
  v_withdrawn_band_ids uuid[] := ARRAY[]::uuid[];
  v_handover_band_ids uuid[] := ARRAY[]::uuid[];
  v_is_performer boolean := false;
  v_is_facility boolean := false;
  v_invite record;
  v_refund_result record;
  v_actual_fee integer;
  v_refund_key text;
  v_refund_exists boolean;
  v_processed_application_ids uuid[] := ARRAY[]::uuid[];
  v_pending_direct_notifications jsonb := '[]'::jsonb;
  v_pending_direct_refund_notifications jsonb := '[]'::jsonb;
  v_pending_lesson_notifications jsonb := '[]'::jsonb;
  v_pending_application_notifications jsonb := '[]'::jsonb;
  v_application_notification_batch jsonb := '[]'::jsonb;
  v_pending_band_invitation_notifications jsonb := '[]'::jsonb;
  v_pending_band_disband_notifications jsonb := '[]'::jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_line_user_id IS NULL OR btrim(p_line_user_id) = '' THEN
    RAISE EXCEPTION 'LINEユーザーIDが指定されていません';
  END IF;

  -- 退会対象ユーザーをロック
  SELECT *
  INTO v_user
  FROM public.users
  WHERE line_user_id = p_line_user_id
    AND account_status = 'active'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '有効なユーザーが見つからないか、既に退会しています';
  END IF;

  -- user_typeは主プロフィール種別として維持しつつ、実在する両プロフィールを取得する。
  SELECT id, name
  INTO v_performer_id, v_performer_name
  FROM public.performers
  WHERE user_id = v_user.id
  FOR UPDATE;
  v_is_performer := FOUND;

  SELECT id
  INTO v_facility_id
  FROM public.facilities
  WHERE user_id = v_user.id
  FOR UPDATE;
  v_is_facility := FOUND;

  IF NOT v_is_performer AND NOT v_is_facility THEN
    RAISE EXCEPTION '演奏者・施設プロフィールが見つからないため退会できません';
  END IF;

  IF (v_user.user_type = 'performer' AND NOT v_is_performer)
     OR (v_user.user_type = 'facility' AND NOT v_is_facility) THEN
    RAISE EXCEPTION 'ユーザー種別とプロフィール情報が一致しないため退会できません';
  END IF;

  -- 登録履歴の存在確認
  IF NOT EXISTS (
    SELECT 1
    FROM public.line_registration_history
    WHERE line_user_id_hash =
      encode(public.digest(p_line_user_id, 'sha256'), 'hex')
  ) THEN
    RAISE EXCEPTION 'LINE登録履歴が見つからないため退会できません';
  END IF;

  -- 成立済みレッスンがあれば中断
  IF EXISTS (
    SELECT 1
    FROM public.lesson_applications la
    JOIN public.lesson_offers lo
      ON lo.id = la.lesson_offer_id
    JOIN public.performers teacher
      ON teacher.id = lo.performer_id
    JOIN public.performers applicant
      ON applicant.id = la.applicant_performer_id
    WHERE la.status = 'matched'
      AND (
        teacher.user_id = v_user.id
        OR applicant.user_id = v_user.id
      )
  ) THEN
    RAISE EXCEPTION
      '成立済みレッスンが存在します。実施状況を確認してから退会してください';
  END IF;

  -- Capture counterpart notifications before the account-status trigger closes pending lessons.
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'applicationId', q.application_id,
        'recipientUserId', q.recipient_user_id,
        'lineUserId', q.line_user_id,
        'lessonTitle', q.lesson_title
      ) ORDER BY q.application_id, q.recipient_user_id
    ),
    '[]'::jsonb
  )
  INTO v_pending_lesson_notifications
  FROM (
    SELECT DISTINCT
      la.id AS application_id,
      recipient.id AS recipient_user_id,
      recipient.line_user_id,
      lo.title AS lesson_title
    FROM public.lesson_applications la
    JOIN public.lesson_offers lo ON lo.id = la.lesson_offer_id
    JOIN public.performers teacher ON teacher.id = lo.performer_id
    JOIN public.users teacher_user ON teacher_user.id = teacher.user_id
    JOIN public.performers applicant ON applicant.id = la.applicant_performer_id
    JOIN public.users applicant_user ON applicant_user.id = applicant.user_id
    CROSS JOIN LATERAL (
      SELECT applicant_user.id, applicant_user.line_user_id, applicant_user.account_status
      WHERE teacher.user_id = v_user.id
      UNION ALL
      SELECT teacher_user.id, teacher_user.line_user_id, teacher_user.account_status
      WHERE applicant.user_id = v_user.id
    ) AS recipient(id, line_user_id, account_status)
    WHERE la.status = 'pending'
      AND (teacher.user_id = v_user.id OR applicant.user_id = v_user.id)
      AND recipient.id <> v_user.id
      AND recipient.account_status = 'active'
      AND NULLIF(recipient.line_user_id, '') IS NOT NULL
      AND recipient.line_user_id NOT LIKE 'withdrawn:%'
  ) q;

  -- 異議申し立て中のマッチングがあれば中断
  IF EXISTS (
    SELECT 1
    FROM public.matches m
    JOIN public.performance_requests pr
      ON pr.id = m.request_id
    WHERE m.status = 'active'
      AND m.performance_status NOT IN ('completed', 'cancelled')
      AND m.completed_at IS NULL
      AND m.completion_disputed_at IS NOT NULL
      AND (
        (
          v_is_facility
          AND pr.facility_id = v_facility_id
        )
        OR
        (
          v_is_performer
          AND (
            m.performer_id = v_performer_id
            OR COALESCE(
              m.participant_performer_ids,
              ARRAY[]::uuid[]
            ) @> ARRAY[v_performer_id]::uuid[]
          )
        )
      )
  ) THEN
    RAISE EXCEPTION
      '異議申し立て中のマッチングがあります。対応完了後に退会してください';
  END IF;

  -- 進行中マッチングを既存RPCでキャンセル
  FOR v_match IN
    SELECT
      m.id AS match_id,
      m.performer_id,
      m.participant_performer_ids,
      (v_is_facility AND pr.facility_id = v_facility_id) AS is_facility_match,
      pr.title AS request_title,
      pr.facility_id,
      facility.name AS facility_name,
      facility_user.line_user_id AS facility_line_user_id
    FROM public.matches m
    JOIN public.performance_requests pr
      ON pr.id = m.request_id
    JOIN public.facilities facility
      ON facility.id = pr.facility_id
    JOIN public.users facility_user
      ON facility_user.id = facility.user_id
    WHERE m.status = 'active'
      AND m.performance_status NOT IN ('completed', 'cancelled')
      AND m.completed_at IS NULL
      AND (
        (
          v_is_facility
          AND pr.facility_id = v_facility_id
        )
        OR
        (
          v_is_performer
          AND (
            m.performer_id = v_performer_id
            OR COALESCE(
              m.participant_performer_ids,
              ARRAY[]::uuid[]
            ) @> ARRAY[v_performer_id]::uuid[]
          )
        )
      )
    ORDER BY m.matched_at
    FOR UPDATE OF m
  LOOP
    -- 既存のキャンセル・返金処理を再利用
    IF v_match.is_facility_match THEN
      v_cancel_result :=
        public.cancel_match_with_direct_invite_refund(
          v_match.match_id,
          v_match.facility_id
        );

      IF COALESCE(
        (v_cancel_result->>'success')::boolean,
        false
      ) IS NOT TRUE THEN
        RAISE EXCEPTION
          'マッチングのキャンセルに失敗しました: %',
          COALESCE(
            v_cancel_result->>'errorMessage',
            v_match.match_id::text
          );
      END IF;

      v_refund_amount := COALESCE((v_cancel_result->>'refundAmount')::integer, 0);
      v_cancelled_count := v_cancelled_count + 1;
    ELSE
      -- Performer withdrawal never auto-cancels an established engagement.
      v_refund_amount := 0;
    END IF;

    -- 施設退会：参加演奏者全員分の通知情報を作成
    IF v_match.is_facility_match THEN
      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'lineUserId', recipients.line_user_id,
            'matchId', v_match.match_id,
            'requestTitle', v_match.request_title,
            'facilityName', v_match.facility_name,
            'performerName', recipients.performer_name,
            'withdrawnUserType', 'facility',
            'refundAmount', v_refund_amount
          )
        ),
        '[]'::jsonb
      )
      INTO v_match_notifications
      FROM (
        SELECT DISTINCT
          u.line_user_id,
          p.name AS performer_name
        FROM unnest(
          COALESCE(
            v_match.participant_performer_ids,
            ARRAY[]::uuid[]
          ) || ARRAY[v_match.performer_id]::uuid[]
        ) AS participant(performer_id)
        JOIN public.performers p
          ON p.id = participant.performer_id
        JOIN public.users u
          ON u.id = p.user_id
        WHERE u.account_status = 'active'
          AND u.line_user_id IS NOT NULL
          AND u.line_user_id NOT LIKE 'withdrawn:%'
          AND u.id <> v_user.id
      ) recipients;

    -- 演奏者退会：相手の施設に通知情報を作成
    ELSE
      v_match_notifications :=
        CASE
          WHEN v_match.facility_line_user_id IS NOT NULL
            AND v_match.facility_line_user_id NOT LIKE 'withdrawn:%'
            AND v_match.facility_line_user_id <> p_line_user_id
          THEN jsonb_build_array(
            jsonb_build_object(
              'lineUserId', v_match.facility_line_user_id,
              'matchId', v_match.match_id,
              'requestTitle', v_match.request_title,
              'facilityName', v_match.facility_name,
              'performerName', v_performer_name,
              'withdrawnUserType', 'performer',
              'refundAmount', v_refund_amount
            )
          )
          ELSE '[]'::jsonb
        END;
    END IF;

    v_notifications :=
      v_notifications || v_match_notifications;

  END LOOP;

  -- 施設退会：施設が送信した未成立の直接依頼を実際の徴収額で返金し、演奏者へ通知する。
  IF v_is_facility THEN
    FOR v_invite IN
      SELECT
        a.id AS application_id,
        a.request_id,
        a.performer_id,
        pr.title AS request_title,
        facility.name AS facility_name,
        performer.name AS performer_name,
        performer_user.line_user_id AS recipient_line_user_id
      FROM public.applications a
      JOIN public.performance_requests pr ON pr.id = a.request_id
      JOIN public.facilities facility ON facility.id = pr.facility_id
      JOIN public.performers performer ON performer.id = a.performer_id
      JOIN public.users performer_user ON performer_user.id = performer.user_id
      WHERE pr.facility_id = v_facility_id
        AND a.source = 'facility_invite'
        AND a.status = 'pending'
      ORDER BY a.id
    LOOP
      IF v_invite.application_id = ANY(v_processed_application_ids) THEN
        CONTINUE;
      END IF;

      v_refund_key := 'direct_invite_refund:' || v_invite.application_id::text;
      SELECT EXISTS (
        SELECT 1 FROM public.coin_transactions ct
        WHERE ct.idempotency_key = v_refund_key
      ) INTO v_refund_exists;

      SELECT -ct.amount
      INTO v_actual_fee
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key =
          'direct_invite_fee:' || v_invite.request_id::text || ':' || v_invite.performer_id::text
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
        AND ct.request_id = v_invite.request_id
        AND ct.application_id = v_invite.application_id;

      IF v_actual_fee IS NULL THEN
        -- No debit exists: cancel the pending invite without inventing a refund.
        UPDATE public.applications
        SET status = 'rejected'
        WHERE id = v_invite.application_id AND status = 'pending';
        UPDATE public.application_attempts
        SET status = 'rejected', updated_at = now()
        WHERE application_id = v_invite.application_id AND status = 'pending';
        IF v_invite.recipient_line_user_id IS NOT NULL
           AND v_invite.recipient_line_user_id NOT LIKE 'withdrawn:%'
           AND v_invite.recipient_line_user_id <> p_line_user_id THEN
          v_pending_direct_notifications := v_pending_direct_notifications || jsonb_build_array(
            jsonb_build_object('lineUserId', v_invite.recipient_line_user_id,
              'applicationId', v_invite.application_id, 'requestId', v_invite.request_id,
              'requestTitle', v_invite.request_title, 'facilityName', v_invite.facility_name,
              'performerName', v_invite.performer_name, 'refundAmount', 0)
          );
        END IF;
        v_processed_application_ids := array_append(v_processed_application_ids, v_invite.application_id);
        CONTINUE;
      END IF;

      SELECT * INTO v_refund_result
      FROM public.reject_direct_invitation_with_refund_for_withdrawal(
        v_invite.application_id, v_invite.performer_id
      );

      IF NOT COALESCE(v_refund_result.success, false) THEN
        RAISE EXCEPTION '退会時の未成立直接依頼返金に失敗しました: %',
          COALESCE(v_refund_result.error_message, v_invite.application_id::text);
      END IF;

      UPDATE public.application_attempts
      SET status = 'rejected', updated_at = now()
      WHERE application_id = v_invite.application_id AND status = 'pending';
      v_processed_application_ids := array_append(v_processed_application_ids, v_invite.application_id);
      IF NOT v_refund_exists AND COALESCE(v_actual_fee, 0) > 0
         AND v_invite.recipient_line_user_id IS NOT NULL
         AND v_invite.recipient_line_user_id NOT LIKE 'withdrawn:%'
         AND v_invite.recipient_line_user_id <> p_line_user_id THEN
        v_pending_direct_notifications := v_pending_direct_notifications || jsonb_build_array(
          jsonb_build_object(
            'lineUserId', v_invite.recipient_line_user_id,
            'applicationId', v_invite.application_id,
            'requestId', v_invite.request_id,
            'requestTitle', v_invite.request_title,
            'facilityName', v_invite.facility_name,
            'performerName', v_invite.performer_name,
            'refundAmount', v_actual_fee
          )
        );
      END IF;
    END LOOP;
  END IF;

  -- 演奏者退会：本人が受信した未成立の直接依頼を返金し、元の施設ユーザーへ通知する。
  IF v_is_performer THEN
    FOR v_invite IN
      SELECT
        a.id AS application_id,
        a.request_id,
        a.performer_id,
        pr.title AS request_title,
        facility.name AS facility_name,
        facility_user.line_user_id AS recipient_line_user_id,
        performer.name AS performer_name
      FROM public.applications a
      JOIN public.performance_requests pr ON pr.id = a.request_id
      JOIN public.facilities facility ON facility.id = pr.facility_id
      JOIN public.users facility_user ON facility_user.id = facility.user_id
      JOIN public.performers performer ON performer.id = a.performer_id
      WHERE a.performer_id = v_performer_id
        AND a.source = 'facility_invite'
        AND a.status = 'pending'
      ORDER BY a.id
    LOOP
      IF v_invite.application_id = ANY(v_processed_application_ids) THEN
        CONTINUE;
      END IF;

      v_refund_key := 'direct_invite_refund:' || v_invite.application_id::text;
      SELECT EXISTS (
        SELECT 1 FROM public.coin_transactions ct
        WHERE ct.idempotency_key = v_refund_key
      ) INTO v_refund_exists;

      SELECT -ct.amount
      INTO v_actual_fee
      FROM public.coin_transactions ct
      WHERE ct.idempotency_key =
          'direct_invite_fee:' || v_invite.request_id::text || ':' || v_invite.performer_id::text
        AND ct.transaction_type = 'direct_invite_fee'
        AND ct.amount < 0
        AND ct.request_id = v_invite.request_id
        AND ct.application_id = v_invite.application_id;

      IF v_actual_fee IS NULL THEN
        -- No debit exists: cancel the pending invite without inventing a refund.
        UPDATE public.applications
        SET status = 'rejected'
        WHERE id = v_invite.application_id AND status = 'pending';
        UPDATE public.application_attempts
        SET status = 'rejected', updated_at = now()
        WHERE application_id = v_invite.application_id AND status = 'pending';
        IF v_invite.recipient_line_user_id IS NOT NULL
           AND v_invite.recipient_line_user_id NOT LIKE 'withdrawn:%'
           AND v_invite.recipient_line_user_id <> p_line_user_id THEN
          v_pending_direct_refund_notifications := v_pending_direct_refund_notifications || jsonb_build_array(
            jsonb_build_object('lineUserId', v_invite.recipient_line_user_id,
              'applicationId', v_invite.application_id, 'requestId', v_invite.request_id,
              'requestTitle', v_invite.request_title, 'facilityName', v_invite.facility_name,
              'performerName', v_invite.performer_name, 'refundAmount', 0)
          );
        END IF;
        v_processed_application_ids := array_append(v_processed_application_ids, v_invite.application_id);
        CONTINUE;
      END IF;

      SELECT * INTO v_refund_result
      FROM public.reject_direct_invitation_with_refund_for_withdrawal(
        v_invite.application_id, v_invite.performer_id
      );

      IF NOT COALESCE(v_refund_result.success, false) THEN
        RAISE EXCEPTION '退会時の未成立直接依頼返金に失敗しました: %',
          COALESCE(v_refund_result.error_message, v_invite.application_id::text);
      END IF;

      UPDATE public.application_attempts
      SET status = 'rejected', updated_at = now()
      WHERE application_id = v_invite.application_id AND status = 'pending';
      v_processed_application_ids := array_append(v_processed_application_ids, v_invite.application_id);
      IF NOT v_refund_exists AND COALESCE(v_actual_fee, 0) > 0
         AND v_invite.recipient_line_user_id IS NOT NULL
         AND v_invite.recipient_line_user_id NOT LIKE 'withdrawn:%'
         AND v_invite.recipient_line_user_id <> p_line_user_id THEN
        v_pending_direct_refund_notifications := v_pending_direct_refund_notifications || jsonb_build_array(
          jsonb_build_object(
            'lineUserId', v_invite.recipient_line_user_id,
            'applicationId', v_invite.application_id,
            'requestId', v_invite.request_id,
            'requestTitle', v_invite.request_title,
            'facilityName', v_invite.facility_name,
            'performerName', v_invite.performer_name,
            'refundAmount', v_actual_fee
          )
        );
      END IF;
    END LOOP;
  END IF;

  -- 施設退会処理
  IF v_is_facility THEN
    -- Capture ordinary solo/band applicants before their pending rows are rejected.
    -- Direct invitations are handled above by the fee-aware dedicated flow.
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'applicationId', q.application_id,
          'recipientUserId', q.recipient_user_id,
          'lineUserId', q.line_user_id,
          'requestTitle', q.request_title,
          'withdrawnUserType', 'facility',
          'applicationSource', q.application_source,
          'bandName', q.band_name
        ) ORDER BY q.application_id, q.recipient_user_id
      ), '[]'::jsonb
    )
    INTO v_application_notification_batch
    FROM (
      SELECT DISTINCT
        a.id AS application_id,
        recipient.id AS recipient_user_id,
        recipient.line_user_id,
        pr.title AS request_title,
        a.source AS application_source,
        CASE WHEN a.source = 'band_apply' THEN COALESCE(NULLIF(b.name, ''), 'バンド') ELSE NULL END AS band_name
      FROM public.applications a
      JOIN public.performance_requests pr ON pr.id = a.request_id
      LEFT JOIN public.bands b ON b.id = a.band_id
      JOIN LATERAL (
        SELECT u.id, u.line_user_id
        FROM public.performers p
        JOIN public.users u ON u.id = p.user_id
        WHERE a.source = 'performer_apply'
          AND p.id = a.performer_id
          AND u.account_status = 'active'
        UNION ALL
        SELECT u.id, u.line_user_id
        FROM public.band_members bm
        JOIN public.performers p ON p.id = bm.performer_id
        JOIN public.users u ON u.id = p.user_id
        WHERE a.source = 'band_apply'
          AND bm.band_id = a.band_id
          AND bm.status = 'active'
          AND u.account_status = 'active'
      ) recipient ON true
      WHERE pr.facility_id = v_facility_id
        AND a.status = 'pending'
        AND a.source IN ('performer_apply', 'band_apply')
        AND recipient.id <> v_user.id
        AND NULLIF(recipient.line_user_id, '') IS NOT NULL
        AND recipient.line_user_id NOT LIKE 'withdrawn:%'
    ) q;
    v_pending_application_notifications := v_pending_application_notifications || v_application_notification_batch;

    UPDATE public.applications a
    SET status = 'rejected'
    FROM public.performance_requests pr
    WHERE a.request_id = pr.id
      AND pr.facility_id = v_facility_id
      AND a.status = 'pending';

    UPDATE public.application_attempts aa
    SET status = 'rejected', updated_at = now()
    WHERE aa.status = 'pending'
      AND aa.application_id IN (
        SELECT a.id
        FROM public.applications a
        JOIN public.performance_requests pr ON pr.id = a.request_id
        WHERE pr.facility_id = v_facility_id
      );

    UPDATE public.performance_requests
    SET status = 'closed'
    WHERE facility_id = v_facility_id
      AND status IN ('open', 'matched');

    UPDATE public.facilities
    SET
      name = NULL,
      address = NULL,
      description = NULL,
      facility_type = NULL
    WHERE id = v_facility_id;
  END IF;

  -- 演奏者退会処理
  IF v_is_performer THEN
    -- Determine leader-owned bands before capturing/rejecting their pending applications.
    -- Leader-owned bands with an eligible active successor are handed over.
    SELECT COALESCE(array_agg(DISTINCT leader_membership.band_id), ARRAY[]::uuid[])
    INTO v_handover_band_ids
    FROM public.band_members leader_membership
    JOIN public.bands b ON b.id = leader_membership.band_id AND b.status = 'active'
    WHERE leader_membership.performer_id = v_performer_id
      AND leader_membership.status = 'active'
      AND leader_membership.role = 'leader'
      AND EXISTS (
        SELECT 1
        FROM public.band_members successor
        JOIN public.performers successor_performer ON successor_performer.id = successor.performer_id
        JOIN public.users successor_user ON successor_user.id = successor_performer.user_id
        WHERE successor.band_id = leader_membership.band_id
          AND successor.status = 'active'
          AND successor.performer_id <> v_performer_id
          AND successor_user.account_status = 'active'
      );

    -- Disband only when no eligible active member can inherit leadership.
    SELECT COALESCE(array_agg(DISTINCT leader_membership.band_id), ARRAY[]::uuid[])
    INTO v_withdrawn_band_ids
    FROM public.band_members leader_membership
    JOIN public.bands b ON b.id = leader_membership.band_id AND b.status = 'active'
    WHERE leader_membership.performer_id = v_performer_id
      AND leader_membership.status = 'active'
      AND leader_membership.role = 'leader'
      AND NOT (leader_membership.band_id = ANY(v_handover_band_ids));

    -- Transfer each leadership role to the oldest active eligible member.
    UPDATE public.band_members outgoing
    SET role = 'member'
    WHERE outgoing.band_id = ANY(v_handover_band_ids)
      AND outgoing.performer_id = v_performer_id
      AND outgoing.status = 'active'
      AND outgoing.role = 'leader';

    UPDATE public.band_members successor
    SET role = 'leader'
    FROM (
      SELECT DISTINCT ON (bm.band_id) bm.band_id, bm.performer_id
      FROM public.band_members bm
      JOIN public.performers p ON p.id = bm.performer_id
      JOIN public.users u ON u.id = p.user_id
      WHERE bm.band_id = ANY(v_handover_band_ids)
        AND bm.status = 'active'
        AND bm.performer_id <> v_performer_id
        AND u.account_status = 'active'
      ORDER BY bm.band_id, bm.joined_at ASC NULLS LAST, bm.performer_id ASC
    ) chosen
    WHERE successor.band_id = chosen.band_id
      AND successor.performer_id = chosen.performer_id
      AND successor.status = 'active';

    -- Capture facilities affected by this performer's solo applications and by
    -- applications of leader-owned bands that will be disbanded.
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'applicationId', q.application_id,
          'recipientUserId', q.recipient_user_id,
          'lineUserId', q.line_user_id,
          'requestTitle', q.request_title,
          'withdrawnUserType', 'performer',
          'applicationSource', q.application_source,
          'bandName', q.band_name
        ) ORDER BY q.application_id, q.recipient_user_id
      ), '[]'::jsonb
    )
    INTO v_application_notification_batch
    FROM (
      SELECT DISTINCT
        a.id AS application_id,
        recipient.id AS recipient_user_id,
        recipient.line_user_id,
        pr.title AS request_title,
        a.source AS application_source,
        CASE WHEN a.source = 'band_apply' THEN COALESCE(NULLIF(b.name, ''), 'バンド') ELSE NULL END AS band_name
      FROM public.applications a
      JOIN public.performance_requests pr ON pr.id = a.request_id
      LEFT JOIN public.bands b ON b.id = a.band_id
      JOIN public.facilities f ON f.id = pr.facility_id
      JOIN public.users recipient ON recipient.id = f.user_id
      WHERE a.status = 'pending'
        AND recipient.id <> v_user.id
        AND recipient.account_status = 'active'
        AND NULLIF(recipient.line_user_id, '') IS NOT NULL
        AND recipient.line_user_id NOT LIKE 'withdrawn:%'
        AND (
          (a.source = 'performer_apply' AND a.performer_id = v_performer_id)
          OR (a.source = 'band_apply' AND a.band_id = ANY(v_withdrawn_band_ids || v_handover_band_ids))
        )
    ) q;
    v_pending_application_notifications := v_pending_application_notifications || v_application_notification_batch;

    -- 本人の未処理応募を終了
    UPDATE public.applications
    SET status = 'rejected'
    WHERE performer_id = v_performer_id
      AND status = 'pending';

    UPDATE public.application_attempts
    SET status = 'rejected', updated_at = now()
    WHERE performer_id = v_performer_id AND status = 'pending';

    -- レッスン募集を終了。予約コインは残高に加算しない
    UPDATE public.lesson_offers
    SET
      status = 'closed',
      reserved_coins = 0
    WHERE performer_id = v_performer_id
      AND status = 'open';

    -- Capture the other party for pending invitations affected by withdrawal or band disband.
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'invitationId', q.invitation_id,
          'recipientUserId', q.recipient_user_id,
          'lineUserId', q.line_user_id,
          'bandName', q.band_name
        ) ORDER BY q.invitation_id, q.recipient_user_id
      ),
      '[]'::jsonb
    )
    INTO v_pending_band_invitation_notifications
    FROM (
      SELECT DISTINCT
        bi.id AS invitation_id,
        recipient_user.id AS recipient_user_id,
        recipient_user.line_user_id,
        COALESCE(NULLIF(b.name, ''), 'バンド') AS band_name
      FROM public.band_invitations bi
      JOIN public.bands b ON b.id = bi.band_id
      JOIN public.performers recipient_performer
        ON recipient_performer.id = CASE
          WHEN bi.invitee_performer_id = v_performer_id
            THEN bi.inviter_performer_id
          ELSE bi.invitee_performer_id
        END
      JOIN public.users recipient_user ON recipient_user.id = recipient_performer.user_id
      WHERE bi.status = 'pending'
        AND (
          bi.inviter_performer_id = v_performer_id
          OR bi.invitee_performer_id = v_performer_id
          OR bi.band_id = ANY(v_withdrawn_band_ids)
        )
        AND recipient_user.id <> v_user.id
        AND recipient_user.account_status = 'active'
        AND NULLIF(recipient_user.line_user_id, '') IS NOT NULL
        AND recipient_user.line_user_id NOT LIKE 'withdrawn:%'
    ) q;

    -- Capture active members who need to know their leader's band was disbanded.
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'bandId', q.band_id,
          'recipientUserId', q.recipient_user_id,
          'lineUserId', q.line_user_id,
          'bandName', q.band_name
        ) ORDER BY q.band_id, q.recipient_user_id
      ),
      '[]'::jsonb
    )
    INTO v_pending_band_disband_notifications
    FROM (
      SELECT DISTINCT
        b.id AS band_id,
        u.id AS recipient_user_id,
        u.line_user_id,
        COALESCE(NULLIF(b.name, ''), 'バンド') AS band_name
      FROM public.band_members bm
      JOIN public.bands b ON b.id = bm.band_id
      JOIN public.performers p ON p.id = bm.performer_id
      JOIN public.users u ON u.id = p.user_id
      WHERE bm.band_id = ANY(v_withdrawn_band_ids)
        AND bm.status = 'active'
        AND u.id <> v_user.id
        AND u.account_status = 'active'
        AND NULLIF(u.line_user_id, '') IS NOT NULL
        AND u.line_user_id NOT LIKE 'withdrawn:%'
    ) q;

    -- Cancel invitations involving the withdrawing performer and all pending invitations in disbanded bands.
    UPDATE public.band_invitations
    SET status = 'cancelled', responded_at = now()
    WHERE status = 'pending'
      AND (
        inviter_performer_id = v_performer_id
        OR invitee_performer_id = v_performer_id
        OR band_id = ANY(v_withdrawn_band_ids)
      );

    -- リーダーのバンドを解散
    UPDATE public.bands
    SET
      status = 'disbanded',
      updated_at = now()
    WHERE id = ANY(v_withdrawn_band_ids);

    -- 解散したバンドの全メンバーを所属終了
    UPDATE public.band_members
    SET status = 'left'
    WHERE band_id = ANY(v_withdrawn_band_ids)
      AND status = 'active';

    -- 解散したバンドの未処理応募を終了
    UPDATE public.applications
    SET status = 'rejected'
    WHERE band_id = ANY(v_withdrawn_band_ids)
      AND status = 'pending';

    UPDATE public.application_attempts
    SET status = 'rejected', updated_at = now()
    WHERE band_id = ANY(v_withdrawn_band_ids)
      AND status = 'pending';

    -- リーダー以外は本人だけ所属終了
    UPDATE public.band_members
    SET status = 'left'
    WHERE performer_id = v_performer_id
      AND status = 'active'
      AND NOT (
        band_id = ANY(v_withdrawn_band_ids)
      );

    -- 演奏者プロフィールを匿名化
    UPDATE public.performers
    SET
      name = NULL,
      instruments = '{}',
      genres = '{}',
      area = NULL,
      areas = '{}',
      bio = NULL,
      status_level = NULL
    WHERE id = v_performer_id;
  END IF;

  -- LINE登録履歴の退会日時を更新
  UPDATE public.line_registration_history
  SET
    last_withdrawn_at = now(),
    updated_at = now()
  WHERE line_user_id_hash =
    encode(public.digest(p_line_user_id, 'sha256'), 'hex');

  -- 旧アカウントを匿名化し、LINE IDを解放
  UPDATE public.users
  SET
    line_user_id = 'withdrawn:' || id::text,
    account_status = 'withdrawn',
    withdrawn_at = now(),
    display_name = NULL,
    picture_url = NULL,
    avatar_type = 'line',
    avatar_emoji = NULL
  WHERE id = v_user.id;

  RETURN jsonb_build_object(
    'success', true,
    'userId', v_user.id,
    'userType', v_user.user_type,
    'cancelledMatchCount', v_cancelled_count,
    'notifications', v_notifications,
    'pendingDirectInviteNotifications', v_pending_direct_notifications,
    'pendingDirectInviteRefundNotifications', v_pending_direct_refund_notifications,
    'pendingLessonNotifications', v_pending_lesson_notifications,
    'pendingApplicationNotifications', v_pending_application_notifications,
    'pendingBandInvitationNotifications', v_pending_band_invitation_notifications,
    'pendingBandDisbandNotifications', v_pending_band_disband_notifications
  );
END;
$$;


ALTER FUNCTION "public"."withdraw_user_account"("p_line_user_id" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."withdraw_user_account_with_notification_outbox"("p_line_user_id" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_result jsonb;
  v_item jsonb;
  v_line_user_id text;
  v_match_id text;
  v_application_id text;
  v_band_id text;
  v_recipient_user_id text;
  v_text text;
  v_user_type text;
  v_refund_amount integer;
  v_withdrawn_user_type text;
  v_application_source text;
  v_band_name text;
BEGIN
  v_result := public.withdraw_user_account(p_line_user_id);
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'notifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_match_id := v_item->>'matchId';
    v_user_type := v_item->>'withdrawnUserType';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_match_id, '') IS NULL THEN
      CONTINUE;
    END IF;
    v_text := CASE WHEN v_user_type = 'facility'
      THEN '施設が退会したため、マッチングは中止されました。'
      ELSE '演奏者が退会しました。成立済み案件は自動キャンセルされていません。今後の対応をご確認ください。'
    END || ' 案件：' || COALESCE(v_item->>'requestTitle', '案件') ||
      E'\nLINEミニアプリから最新状況をご確認ください。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES (
      'withdrawal_match:' || v_match_id || ':' || v_line_user_id,
      v_line_user_id,
      jsonb_build_array(jsonb_build_object('type', 'text', 'text', v_text))
    ) ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingDirectInviteNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_application_id := v_item->>'applicationId';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_application_id, '') IS NULL THEN CONTINUE; END IF;
    v_text := '施設が退会したため、ダイレクトオファーは取り消されました。案件：' ||
      COALESCE(v_item->>'requestTitle', '案件') || E'\nこの依頼は無効になっています。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES ('withdrawal_direct_cancel:' || v_application_id || ':' || v_line_user_id,
      v_line_user_id, jsonb_build_array(jsonb_build_object('type','text','text',v_text)))
    ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingDirectInviteRefundNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_application_id := v_item->>'applicationId';
    v_refund_amount := COALESCE((v_item->>'refundAmount')::integer, 0);
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_application_id, '') IS NULL THEN CONTINUE; END IF;
    v_text := '演奏者が退会したため、ダイレクトオファーは取り消されました。案件：' ||
      COALESCE(v_item->>'requestTitle', '案件') ||
      CASE WHEN v_refund_amount > 0
        THEN E'\n直接依頼手数料' || v_refund_amount::text || 'コインを施設へ返金しました。'
        ELSE E'\nマッチング成立前の手数料徴収はなく、返金はありません。' END;
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES ('withdrawal_direct_refund:' || v_application_id || ':' || v_line_user_id,
      v_line_user_id, jsonb_build_array(jsonb_build_object('type','text','text',v_text)))
    ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingApplicationNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_application_id := v_item->>'applicationId';
    v_recipient_user_id := v_item->>'recipientUserId';
    v_withdrawn_user_type := v_item->>'withdrawnUserType';
    v_application_source := v_item->>'applicationSource';
    v_band_name := v_item->>'bandName';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_application_id, '') IS NULL OR NULLIF(v_recipient_user_id, '') IS NULL
       OR v_withdrawn_user_type IS NULL
       OR v_withdrawn_user_type NOT IN ('facility', 'performer') THEN
      CONTINUE;
    END IF;
    IF v_withdrawn_user_type = 'facility' THEN
      v_text := CASE WHEN v_application_source = 'band_apply'
        THEN '応募先施設の退会に伴い、バンド「' || COALESCE(v_band_name, 'バンド') || '」の応募は取り消されました。'
        ELSE '応募先施設の退会に伴い、演奏応募は取り消されました。' END;
    ELSE
      v_text := CASE WHEN v_application_source = 'band_apply'
        THEN '応募バンドのリーダー退会・解散に伴い、バンド「' || COALESCE(v_band_name, 'バンド') || '」の応募は取り消されました。'
        ELSE '応募者の退会に伴い、演奏応募は取り消されました。' END;
    END IF;
    v_text := v_text || ' 案件：' || COALESCE(v_item->>'requestTitle', '案件') ||
      E'\nLINEミニアプリから最新状況をご確認ください。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES (
      'withdrawal_application:' || v_application_id || ':' || v_recipient_user_id,
      v_line_user_id,
      jsonb_build_array(jsonb_build_object('type', 'text', 'text', v_text))
    ) ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingLessonNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_application_id := v_item->>'applicationId';
    v_recipient_user_id := v_item->>'recipientUserId';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_application_id, '') IS NULL OR NULLIF(v_recipient_user_id, '') IS NULL THEN CONTINUE; END IF;
    v_text := '相手ユーザーの退会に伴い、レッスン応募は取り消されました。募集：' ||
      COALESCE(v_item->>'lessonTitle', 'レッスン');
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES ('withdrawal_lesson_application:' || v_application_id || ':' || v_recipient_user_id,
      v_line_user_id, jsonb_build_array(jsonb_build_object('type','text','text',v_text)))
    ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingBandInvitationNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_application_id := v_item->>'invitationId';
    v_recipient_user_id := v_item->>'recipientUserId';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_application_id, '') IS NULL OR NULLIF(v_recipient_user_id, '') IS NULL THEN CONTINUE; END IF;
    v_text := '退会またはバンド解散に伴い、バンド「' || COALESCE(v_item->>'bandName','バンド') ||
      '」への参加招待は取り消されました。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES ('withdrawal_band_invitation:' || v_application_id || ':' || v_recipient_user_id,
      v_line_user_id, jsonb_build_array(jsonb_build_object('type','text','text',v_text)))
    ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(COALESCE(v_result->'pendingBandDisbandNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_band_id := v_item->>'bandId';
    v_recipient_user_id := v_item->>'recipientUserId';
    IF NULLIF(v_line_user_id, '') IS NULL OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_band_id, '') IS NULL OR NULLIF(v_recipient_user_id, '') IS NULL THEN CONTINUE; END IF;
    v_text := 'リーダーの退会に伴い、バンド「' || COALESCE(v_item->>'bandName','バンド') || '」は解散しました。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES ('withdrawal_band_disband:' || v_band_id || ':' || v_recipient_user_id,
      v_line_user_id, jsonb_build_array(jsonb_build_object('type','text','text',v_text)))
    ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  RETURN v_result;
END;
$$;


ALTER FUNCTION "public"."withdraw_user_account_with_notification_outbox"("p_line_user_id" "text") OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."admin_announcements" (
    "id" smallint NOT NULL,
    "message" "text" DEFAULT ''::"text" NOT NULL,
    "is_active" boolean DEFAULT false NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by_line_user_id" "text",
    CONSTRAINT "admin_announcements_id_check" CHECK (("id" = 1))
);


ALTER TABLE "public"."admin_announcements" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."application_attempts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "application_id" "uuid" NOT NULL,
    "request_id" "uuid" NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "band_id" "uuid",
    "payer_user_id" "uuid" NOT NULL,
    "source" "text" NOT NULL,
    "fee_type" "text" NOT NULL,
    "fee_amount" integer NOT NULL,
    "fee_due" boolean DEFAULT true NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "started_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "matched_at" timestamp with time zone,
    "fee_charged_at" timestamp with time zone,
    "match_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "participant_performer_ids" "uuid"[],
    "participant_snapshot_available" boolean DEFAULT false NOT NULL,
    "band_name_snapshot" "text",
    "band_description_snapshot" "text",
    "band_leader_performer_id_snapshot" "uuid",
    "band_snapshot_available" boolean DEFAULT false NOT NULL,
    "snapshot_quarantine_reason" "text",
    CONSTRAINT "application_attempts_fee_amount_check" CHECK (("fee_amount" > 0)),
    CONSTRAINT "application_attempts_fee_type_check" CHECK (("fee_type" = ANY (ARRAY['application_fee'::"text", 'direct_invite_fee'::"text"]))),
    CONSTRAINT "application_attempts_source_check" CHECK (("source" = ANY (ARRAY['performer_apply'::"text", 'band_apply'::"text", 'facility_invite'::"text"]))),
    CONSTRAINT "application_attempts_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'matched'::"text", 'expired'::"text", 'rejected'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."application_attempts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."application_band_trade_history" (
    "request_id" "uuid" NOT NULL,
    "band_id" "uuid" NOT NULL,
    "application_id" "uuid" NOT NULL,
    "attempt_id" "uuid" NOT NULL,
    "first_attempted_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."application_band_trade_history" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."application_participant_claims" (
    "request_id" "uuid" NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "application_id" "uuid" NOT NULL,
    "attempt_id" "uuid" NOT NULL,
    "band_id" "uuid",
    "source" "text" NOT NULL,
    "claimed_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."application_participant_claims" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."applications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "message" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "source" "text" DEFAULT 'performer_apply'::"text" NOT NULL,
    "band_id" "uuid",
    CONSTRAINT "applications_band_source_check" CHECK (((("source" = 'band_apply'::"text") AND ("band_id" IS NOT NULL)) OR (("source" = ANY (ARRAY['performer_apply'::"text", 'facility_invite'::"text"])) AND ("band_id" IS NULL)))),
    CONSTRAINT "applications_source_check" CHECK (("source" = ANY (ARRAY['performer_apply'::"text", 'facility_invite'::"text", 'band_apply'::"text"]))),
    CONSTRAINT "applications_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'accepted'::"text", 'rejected'::"text"])))
);


ALTER TABLE "public"."applications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."band_invitations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "band_id" "uuid" NOT NULL,
    "inviter_performer_id" "uuid" NOT NULL,
    "invitee_performer_id" "uuid" NOT NULL,
    "message" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "responded_at" timestamp with time zone,
    CONSTRAINT "band_invitations_check" CHECK (("inviter_performer_id" <> "invitee_performer_id")),
    CONSTRAINT "band_invitations_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'accepted'::"text", 'rejected'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."band_invitations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."band_members" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "band_id" "uuid" NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "role" "text" DEFAULT 'member'::"text" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "joined_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "band_members_role_check" CHECK (("role" = ANY (ARRAY['leader'::"text", 'member'::"text"]))),
    CONSTRAINT "band_members_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'left'::"text"])))
);


ALTER TABLE "public"."band_members" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."band_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "band_id" "uuid" NOT NULL,
    "sender_performer_id" "uuid" NOT NULL,
    "message" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "band_messages_message_check" CHECK ((("char_length"(TRIM(BOTH FROM "message")) >= 1) AND ("char_length"(TRIM(BOTH FROM "message")) <= 2000)))
);


ALTER TABLE "public"."band_messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."bands" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "created_by_performer_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "bands_name_check" CHECK ((("char_length"(TRIM(BOTH FROM "name")) >= 1) AND ("char_length"(TRIM(BOTH FROM "name")) <= 100))),
    CONSTRAINT "bands_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'disbanded'::"text"])))
);


ALTER TABLE "public"."bands" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coin_rate_settings" (
    "id" integer NOT NULL,
    "application_fee_coins" integer DEFAULT 10 NOT NULL,
    "direct_invitation_fee_coins" integer DEFAULT 100 NOT NULL,
    "match_fee_coins" integer DEFAULT 100 NOT NULL,
    "completion_fee_percent" numeric(5,2) DEFAULT 1.00 NOT NULL,
    "free_lesson_match_fee_coins" integer DEFAULT 5 NOT NULL,
    "paid_lesson_fee_percent" numeric(5,2) DEFAULT 1.00 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by_line_user_id" "text",
    "performance_reward_fee_percent" numeric(5,2) DEFAULT 10 NOT NULL,
    "lesson_match_fee_percent" numeric(5,2) DEFAULT 10 NOT NULL,
    "coin_purchase_yen_per_coin" integer DEFAULT 10 NOT NULL,
    CONSTRAINT "coin_rate_settings_application_fee_coins_check" CHECK ((("application_fee_coins" >= 1) AND ("application_fee_coins" <= 1000000))),
    CONSTRAINT "coin_rate_settings_coin_purchase_yen_per_coin_check" CHECK ((("coin_purchase_yen_per_coin" >= 1) AND ("coin_purchase_yen_per_coin" <= 100000))),
    CONSTRAINT "coin_rate_settings_completion_fee_percent_check" CHECK ((("completion_fee_percent" >= (0)::numeric) AND ("completion_fee_percent" <= (100)::numeric))),
    CONSTRAINT "coin_rate_settings_direct_invitation_fee_coins_check" CHECK ((("direct_invitation_fee_coins" >= 1) AND ("direct_invitation_fee_coins" <= 1000000))),
    CONSTRAINT "coin_rate_settings_free_lesson_match_fee_coins_check" CHECK ((("free_lesson_match_fee_coins" >= 1) AND ("free_lesson_match_fee_coins" <= 1000000))),
    CONSTRAINT "coin_rate_settings_id_check" CHECK (("id" = 1)),
    CONSTRAINT "coin_rate_settings_lesson_match_fee_percent_check" CHECK ((("lesson_match_fee_percent" >= (0)::numeric) AND ("lesson_match_fee_percent" <= (100)::numeric))),
    CONSTRAINT "coin_rate_settings_match_fee_coins_check" CHECK ((("match_fee_coins" >= 1) AND ("match_fee_coins" <= 1000000))),
    CONSTRAINT "coin_rate_settings_paid_lesson_fee_percent_check" CHECK ((("paid_lesson_fee_percent" >= (0)::numeric) AND ("paid_lesson_fee_percent" <= (100)::numeric))),
    CONSTRAINT "coin_rate_settings_performance_reward_fee_percent_check" CHECK ((("performance_reward_fee_percent" >= (0)::numeric) AND ("performance_reward_fee_percent" <= (100)::numeric)))
);


ALTER TABLE "public"."coin_rate_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coin_transactions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "amount" integer NOT NULL,
    "transaction_type" "text" NOT NULL,
    "description" "text" NOT NULL,
    "balance_after" integer NOT NULL,
    "request_id" "uuid",
    "match_id" "uuid",
    "application_id" "uuid",
    "review_id" "uuid",
    "created_by_user_id" "uuid",
    "idempotency_key" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "band_id" "uuid",
    "source_transaction_id" "uuid",
    "lesson_application_id" "uuid",
    CONSTRAINT "coin_transactions_amount_check" CHECK (("amount" <> 0)),
    CONSTRAINT "coin_transactions_transaction_type_check" CHECK (("transaction_type" = ANY (ARRAY['application_fee'::"text", 'direct_invite_fee'::"text", 'match_fee'::"text", 'review_reward'::"text", 'admin_adjustment'::"text", 'video_reward'::"text", 'purchase_credit'::"text", 'donation_credit'::"text", 'lesson_match_fee'::"text", 'performer_reward_fee'::"text", 'facility_reward_fee'::"text", 'event_participation_fee'::"text", 'rental_match_fee'::"text", 'band_transfer'::"text"])))
);


ALTER TABLE "public"."coin_transactions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."completion_dispute_admin_actions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "case_id" "uuid" NOT NULL,
    "admin_line_user_id" "text" NOT NULL,
    "action_type" "text" NOT NULL,
    "note" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "completion_dispute_admin_actions_action_type_check" CHECK (("action_type" = ANY (ARRAY['started'::"text", 'note'::"text", 'resolved'::"text"])))
);


ALTER TABLE "public"."completion_dispute_admin_actions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."completion_dispute_admin_cases" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "match_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'in_progress'::"text" NOT NULL,
    "dispute_reason" "text" NOT NULL,
    "disputed_by" "text" NOT NULL,
    "disputed_at" timestamp with time zone NOT NULL,
    "resolved_at" timestamp with time zone,
    "resolved_by_line_user_id" "text",
    "resolution_note" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "resolution_source" "text" DEFAULT 'admin'::"text" NOT NULL,
    CONSTRAINT "completion_dispute_admin_cases_resolution_check" CHECK (((("status" = 'in_progress'::"text") AND ("resolved_at" IS NULL) AND ("resolved_by_line_user_id" IS NULL)) OR (("status" = 'resolved'::"text") AND ("resolved_at" IS NOT NULL) AND ((("resolution_source" = 'admin'::"text") AND ("resolved_by_line_user_id" IS NOT NULL)) OR (("resolution_source" = 'bilateral_agreement'::"text") AND ("resolved_by_line_user_id" IS NULL)))))),
    CONSTRAINT "completion_dispute_admin_cases_resolution_source_check" CHECK (("resolution_source" = ANY (ARRAY['admin'::"text", 'bilateral_agreement'::"text"]))),
    CONSTRAINT "completion_dispute_admin_cases_status_check" CHECK (("status" = ANY (ARRAY['in_progress'::"text", 'resolved'::"text"])))
);


ALTER TABLE "public"."completion_dispute_admin_cases" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."completion_dispute_history" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "match_id" "uuid" NOT NULL,
    "completion_disputed_at" timestamp with time zone NOT NULL,
    "completion_disputed_by" "text" NOT NULL,
    "completion_dispute_reason" "text" NOT NULL,
    "facility_agreed_at" timestamp with time zone NOT NULL,
    "performer_agreed_at" timestamp with time zone NOT NULL,
    "resolved_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."completion_dispute_history" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."conversations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "match_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."conversations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."facilities" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "name" "text",
    "facility_type" "text",
    "address" "text",
    "description" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."facilities" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."favorites" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "target_user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "favorites_check" CHECK (("user_id" <> "target_user_id"))
);


ALTER TABLE "public"."favorites" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."function_backup_20261104" (
    "function_signature" "text" NOT NULL,
    "function_definition" "text" NOT NULL,
    "backed_up_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."function_backup_20261104" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."idempotency_operations" (
    "operation_id" "uuid" NOT NULL,
    "actor_user_id" "uuid" NOT NULL,
    "operation_type" "text" NOT NULL,
    "payload_hash" "text" NOT NULL,
    "result" "jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "idempotency_operations_operation_type_check" CHECK (("operation_type" = ANY (ARRAY['personal_application'::"text", 'band_application'::"text"])))
);


ALTER TABLE "public"."idempotency_operations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inquiries" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "category" "text" NOT NULL,
    "subject" "text" NOT NULL,
    "message" "text" NOT NULL,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "admin_reply" "text",
    "replied_by_user_id" "uuid",
    "replied_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "inquiries_category_check" CHECK (("category" = ANY (ARRAY['bug'::"text", 'account'::"text", 'coins'::"text", 'suggestion'::"text", 'other'::"text"]))),
    CONSTRAINT "inquiries_message_check" CHECK ((("char_length"("message") >= 1) AND ("char_length"("message") <= 5000))),
    CONSTRAINT "inquiries_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'in_progress'::"text", 'resolved'::"text"]))),
    CONSTRAINT "inquiries_subject_check" CHECK ((("char_length"("subject") >= 1) AND ("char_length"("subject") <= 100)))
);


ALTER TABLE "public"."inquiries" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."lesson_applications" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "lesson_offer_id" "uuid" NOT NULL,
    "applicant_performer_id" "uuid" NOT NULL,
    "message" "text",
    "status" "text" DEFAULT 'matched'::"text" NOT NULL,
    "matched_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "lesson_applications_status_check" CHECK (("status" = ANY (ARRAY['matched'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."lesson_applications" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."lesson_fee_snapshots" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "lesson_application_id" "uuid" NOT NULL,
    "lesson_offer_id" "uuid" NOT NULL,
    "payer_user_id" "uuid" NOT NULL,
    "base_amount_yen" bigint NOT NULL,
    "fee_percent" numeric(5,2) NOT NULL,
    "fee_amount_yen" bigint NOT NULL,
    "yen_per_coin" numeric(12,4) NOT NULL,
    "fee_amount_coins" integer NOT NULL,
    "coin_transaction_id" "uuid",
    "charged_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "lesson_fee_snapshots_base_amount_yen_check" CHECK (("base_amount_yen" >= 0)),
    CONSTRAINT "lesson_fee_snapshots_fee_amount_coins_check" CHECK (("fee_amount_coins" >= 0)),
    CONSTRAINT "lesson_fee_snapshots_fee_amount_yen_check" CHECK (("fee_amount_yen" >= 0)),
    CONSTRAINT "lesson_fee_snapshots_fee_percent_check" CHECK ((("fee_percent" >= (0)::numeric) AND ("fee_percent" <= (100)::numeric))),
    CONSTRAINT "lesson_fee_snapshots_yen_per_coin_check" CHECK (("yen_per_coin" > (0)::numeric))
);


ALTER TABLE "public"."lesson_fee_snapshots" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."lesson_offers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "title" "text" NOT NULL,
    "description" "text",
    "instruments" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "genres" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    "area" "text",
    "lesson_date" "date",
    "start_time" time without time zone,
    "end_time" time without time zone,
    "lesson_fee" integer DEFAULT 0 NOT NULL,
    "capacity" integer DEFAULT 5 NOT NULL,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "reserved_coins" integer DEFAULT 0 NOT NULL,
    "target_levels" "text"[] DEFAULT ARRAY['初心者'::"text", 'アマ'::"text", 'プロ'::"text"] NOT NULL,
    "address" "text",
    CONSTRAINT "lesson_offers_capacity_check" CHECK ((("capacity" >= 1) AND ("capacity" <= 100))),
    CONSTRAINT "lesson_offers_check" CHECK (((("lesson_date" IS NULL) AND ("start_time" IS NULL) AND ("end_time" IS NULL)) OR (("lesson_date" IS NOT NULL) AND ("start_time" IS NOT NULL) AND ("end_time" IS NOT NULL) AND ("end_time" > "start_time")))),
    CONSTRAINT "lesson_offers_lesson_fee_check" CHECK (("lesson_fee" >= 0)),
    CONSTRAINT "lesson_offers_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'closed'::"text"])))
);


ALTER TABLE "public"."lesson_offers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."line_notification_outbox" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "event_key" "text" NOT NULL,
    "recipient_line_user_id" "text" NOT NULL,
    "messages" "jsonb" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "attempt_count" integer DEFAULT 0 NOT NULL,
    "available_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "locked_at" timestamp with time zone,
    "last_error" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "sent_at" timestamp with time zone,
    CONSTRAINT "line_notification_outbox_attempt_count_check" CHECK (("attempt_count" >= 0)),
    CONSTRAINT "line_notification_outbox_messages_check" CHECK (("jsonb_typeof"("messages") = 'array'::"text")),
    CONSTRAINT "line_notification_outbox_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'processing'::"text", 'sent'::"text", 'failed'::"text"])))
);


ALTER TABLE "public"."line_notification_outbox" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."line_registration_history" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "line_user_id_hash" "text" NOT NULL,
    "first_registered_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_registered_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_withdrawn_at" timestamp with time zone,
    "registration_count" integer DEFAULT 1 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."line_registration_history" OWNER TO "postgres";


COMMENT ON TABLE "public"."line_registration_history" IS 'LINE IDの登録履歴を匿名ハッシュで保持し、退会後の再登録時に初期コインの再付与を防止する';



CREATE TABLE IF NOT EXISTS "public"."match_fee_snapshots" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "match_id" "uuid" NOT NULL,
    "request_id" "uuid" NOT NULL,
    "application_id" "uuid",
    "fee_kind" "text" NOT NULL,
    "payer_user_id" "uuid" NOT NULL,
    "base_amount_yen" bigint NOT NULL,
    "fee_percent" numeric(5,2) NOT NULL,
    "fee_amount_yen" bigint NOT NULL,
    "yen_per_coin" numeric(12,4) NOT NULL,
    "fee_amount_coins" integer NOT NULL,
    "coin_transaction_id" "uuid",
    "charged_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "match_fee_snapshots_base_amount_yen_check" CHECK (("base_amount_yen" >= 0)),
    CONSTRAINT "match_fee_snapshots_fee_amount_coins_check" CHECK (("fee_amount_coins" >= 0)),
    CONSTRAINT "match_fee_snapshots_fee_amount_yen_check" CHECK (("fee_amount_yen" >= 0)),
    CONSTRAINT "match_fee_snapshots_fee_kind_check" CHECK (("fee_kind" = ANY (ARRAY['performance_reward'::"text", 'lesson_match'::"text"]))),
    CONSTRAINT "match_fee_snapshots_fee_percent_check" CHECK ((("fee_percent" >= (0)::numeric) AND ("fee_percent" <= (100)::numeric))),
    CONSTRAINT "match_fee_snapshots_yen_per_coin_check" CHECK (("yen_per_coin" > (0)::numeric))
);


ALTER TABLE "public"."match_fee_snapshots" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."matches" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "request_id" "uuid" NOT NULL,
    "performer_id" "uuid" NOT NULL,
    "matched_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "performance_status" "text" DEFAULT 'scheduled'::"text" NOT NULL,
    "completed_at" timestamp with time zone,
    "performer_completion_reported_at" timestamp with time zone,
    "facility_completion_reported_at" timestamp with time zone,
    "completion_disputed_at" timestamp with time zone,
    "completion_disputed_by" "text",
    "completion_dispute_reason" "text",
    "completion_method" "text",
    "completion_dispute_facility_agreed_at" timestamp with time zone,
    "completion_dispute_performer_agreed_at" timestamp with time zone,
    "completion_fee_eligible" boolean DEFAULT false NOT NULL,
    "band_id" "uuid",
    "participant_count" integer DEFAULT 1 NOT NULL,
    "participant_performer_ids" "uuid"[],
    "application_id" "uuid" NOT NULL,
    "participant_snapshot_available" boolean DEFAULT false NOT NULL,
    "band_name_snapshot" "text",
    "band_description_snapshot" "text",
    "band_leader_performer_id_snapshot" "uuid",
    "band_snapshot_available" boolean DEFAULT false NOT NULL,
    CONSTRAINT "matches_participant_count_check" CHECK (("participant_count" >= 1)),
    CONSTRAINT "matches_performance_status_check" CHECK (("performance_status" = ANY (ARRAY['scheduled'::"text", 'completed'::"text", 'cancelled'::"text"]))),
    CONSTRAINT "matches_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'cancelled'::"text"])))
);


ALTER TABLE "public"."matches" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "conversation_id" "uuid" NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "message" "text" NOT NULL,
    "read_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payment_feature_settings" (
    "id" integer DEFAULT 1 NOT NULL,
    "coin_purchase_enabled" boolean DEFAULT false NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_by_line_user_id" "text",
    CONSTRAINT "payment_feature_settings_id_check" CHECK (("id" = 1))
);


ALTER TABLE "public"."payment_feature_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payment_orders" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "payment_type" "text" DEFAULT 'coin_purchase'::"text" NOT NULL,
    "payer_user_id" "uuid" NOT NULL,
    "amount_jpy" integer NOT NULL,
    "currency" "text" DEFAULT 'jpy'::"text" NOT NULL,
    "coin_amount" integer NOT NULL,
    "coin_rate_yen" integer NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "stripe_checkout_session_id" "text",
    "stripe_payment_intent_id" "text",
    "stripe_checkout_url" "text",
    "request_key" "text",
    "description" "text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "paid_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "payment_orders_amount_jpy_check" CHECK ((("amount_jpy" >= 1) AND ("amount_jpy" <= 315000))),
    CONSTRAINT "payment_orders_coin_amount_check" CHECK (("coin_amount" > 0)),
    CONSTRAINT "payment_orders_coin_amount_consistency" CHECK (((("coin_amount")::bigint * ("coin_rate_yen")::bigint) = ("amount_jpy")::bigint)),
    CONSTRAINT "payment_orders_coin_rate_yen_check" CHECK ((("coin_rate_yen" >= 1) AND ("coin_rate_yen" <= 100000))),
    CONSTRAINT "payment_orders_currency_check" CHECK (("currency" = 'jpy'::"text")),
    CONSTRAINT "payment_orders_payment_type_check" CHECK (("payment_type" = 'coin_purchase'::"text")),
    CONSTRAINT "payment_orders_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'paid'::"text", 'paid_review'::"text", 'failed'::"text", 'cancelled'::"text", 'refunded'::"text", 'partially_refunded'::"text"])))
);


ALTER TABLE "public"."payment_orders" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."performance_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "facility_id" "uuid" NOT NULL,
    "title" "text" NOT NULL,
    "description" "text",
    "performance_date" "date" NOT NULL,
    "start_time" time without time zone NOT NULL,
    "end_time" time without time zone NOT NULL,
    "area" "text",
    "instruments" "text"[] DEFAULT '{}'::"text"[],
    "genres" "text"[] DEFAULT '{}'::"text"[],
    "reward" integer,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "target_levels" "text"[],
    "application_deadline" "date" NOT NULL,
    "request_type" "text" DEFAULT 'performance'::"text" NOT NULL,
    "max_participants" integer,
    "participation_fee" integer,
    "rental_fee" integer,
    "venue_address" "text",
    CONSTRAINT "performance_requests_deadline_before_performance" CHECK (("application_deadline" < "performance_date")),
    CONSTRAINT "performance_requests_max_participants_check" CHECK ((("max_participants" IS NULL) OR ("max_participants" > 0))),
    CONSTRAINT "performance_requests_participation_fee_check" CHECK ((("participation_fee" IS NULL) OR ("participation_fee" >= 0))),
    CONSTRAINT "performance_requests_rental_fee_check" CHECK ((("rental_fee" IS NULL) OR ("rental_fee" >= 0))),
    CONSTRAINT "performance_requests_request_type_check" CHECK (("request_type" = ANY (ARRAY['performance'::"text", 'live'::"text", 'festival'::"text", 'session'::"text", 'rental'::"text"]))),
    CONSTRAINT "performance_requests_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'matched'::"text", 'closed'::"text"]))),
    CONSTRAINT "performance_requests_venue_address_length_check" CHECK ((("venue_address" IS NULL) OR ("char_length"("venue_address") <= 500)))
);


ALTER TABLE "public"."performance_requests" OWNER TO "postgres";


COMMENT ON COLUMN "public"."performance_requests"."venue_address" IS '案件ごとに明示的に公開する開催場所住所。施設登録住所から自動転記・公開しない。';



CREATE TABLE IF NOT EXISTS "public"."performers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "name" "text",
    "instruments" "text"[] DEFAULT '{}'::"text"[],
    "genres" "text"[] DEFAULT '{}'::"text"[],
    "area" "text",
    "bio" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "status_level" "text",
    "areas" "text"[] DEFAULT '{}'::"text"[] NOT NULL,
    CONSTRAINT "performers_status_level_check" CHECK (("status_level" = ANY (ARRAY['beginner'::"text", 'amateur'::"text", 'pro'::"text"])))
);


ALTER TABLE "public"."performers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."reviews" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "match_id" "uuid" NOT NULL,
    "reviewer_id" "uuid" NOT NULL,
    "reviewee_id" "uuid" NOT NULL,
    "rating" integer NOT NULL,
    "comment" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "reviews_rating_check" CHECK ((("rating" >= 1) AND ("rating" <= 5)))
);


ALTER TABLE "public"."reviews" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stripe_payment_incident_actions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "incident_id" "uuid" NOT NULL,
    "admin_line_user_id" "text" NOT NULL,
    "action_type" "text" NOT NULL,
    "note" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "stripe_payment_incident_actions_action_type_check" CHECK (("action_type" = ANY (ARRAY['under_review'::"text", 'resolved'::"text", 'dismissed'::"text"]))),
    CONSTRAINT "stripe_payment_incident_actions_note_check" CHECK ((("char_length"("btrim"("note")) >= 1) AND ("char_length"("btrim"("note")) <= 2000)))
);


ALTER TABLE "public"."stripe_payment_incident_actions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stripe_payment_incidents" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "payment_order_id" "uuid" NOT NULL,
    "incident_type" "text" NOT NULL,
    "stripe_payment_intent_id" "text",
    "amount_jpy" integer NOT NULL,
    "currency" "text" DEFAULT 'jpy'::"text" NOT NULL,
    "details" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "resolution_status" "text" DEFAULT 'open'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "resolved_at" timestamp with time zone,
    "resolved_by_line_user_id" "text",
    "stripe_event_created" bigint,
    "stripe_event_id" "text",
    CONSTRAINT "stripe_payment_incidents_amount_jpy_check" CHECK (("amount_jpy" > 0)),
    CONSTRAINT "stripe_payment_incidents_currency_check" CHECK (("currency" = 'jpy'::"text")),
    CONSTRAINT "stripe_payment_incidents_event_created_nonnegative" CHECK ((("stripe_event_created" IS NULL) OR ("stripe_event_created" >= 0))),
    CONSTRAINT "stripe_payment_incidents_resolution_status_check" CHECK (("resolution_status" = ANY (ARRAY['open'::"text", 'under_review'::"text", 'resolved'::"text", 'dismissed'::"text"])))
);


ALTER TABLE "public"."stripe_payment_incidents" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stripe_webhook_events" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "stripe_event_id" "text" NOT NULL,
    "event_type" "text" NOT NULL,
    "processing_status" "text" DEFAULT 'received'::"text" NOT NULL,
    "error_message" "text",
    "received_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "processed_at" timestamp with time zone,
    "processing_token" "uuid",
    "processing_started_at" timestamp with time zone,
    "attempt_count" integer DEFAULT 0 NOT NULL,
    CONSTRAINT "stripe_webhook_events_attempt_count_check" CHECK (("attempt_count" >= 0)),
    CONSTRAINT "stripe_webhook_events_processing_status_check" CHECK (("processing_status" = ANY (ARRAY['received'::"text", 'processing'::"text", 'processed'::"text", 'ignored'::"text", 'failed'::"text"])))
);


ALTER TABLE "public"."stripe_webhook_events" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "line_user_id" "text" NOT NULL,
    "display_name" "text",
    "picture_url" "text",
    "user_type" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "coin_balance" integer DEFAULT 0 NOT NULL,
    "avatar_type" "text" DEFAULT 'line'::"text" NOT NULL,
    "avatar_emoji" "text",
    "account_status" "text" DEFAULT 'active'::"text" NOT NULL,
    "withdrawn_at" timestamp with time zone,
    "approved_at" timestamp with time zone,
    "approved_by_user_id" "uuid",
    CONSTRAINT "users_account_status_check" CHECK (("account_status" = ANY (ARRAY['active'::"text", 'withdrawn'::"text", 'pending_approval'::"text"]))),
    CONSTRAINT "users_avatar_type_check" CHECK (("avatar_type" = ANY (ARRAY['line'::"text", 'emoji'::"text"]))),
    CONSTRAINT "users_user_type_check" CHECK (("user_type" = ANY (ARRAY['performer'::"text", 'facility'::"text"])))
);


ALTER TABLE "public"."users" OWNER TO "postgres";


ALTER TABLE ONLY "public"."admin_announcements"
    ADD CONSTRAINT "admin_announcements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."application_band_trade_history"
    ADD CONSTRAINT "application_band_trade_history_pkey" PRIMARY KEY ("request_id", "band_id");



ALTER TABLE ONLY "public"."application_participant_claims"
    ADD CONSTRAINT "application_participant_claims_pkey" PRIMARY KEY ("request_id", "performer_id");



ALTER TABLE ONLY "public"."applications"
    ADD CONSTRAINT "applications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."band_invitations"
    ADD CONSTRAINT "band_invitations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."band_members"
    ADD CONSTRAINT "band_members_band_id_performer_id_key" UNIQUE ("band_id", "performer_id");



ALTER TABLE ONLY "public"."band_members"
    ADD CONSTRAINT "band_members_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."band_messages"
    ADD CONSTRAINT "band_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bands"
    ADD CONSTRAINT "bands_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coin_rate_settings"
    ADD CONSTRAINT "coin_rate_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_idempotency_key_key" UNIQUE ("idempotency_key");



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."completion_dispute_admin_actions"
    ADD CONSTRAINT "completion_dispute_admin_actions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."completion_dispute_admin_cases"
    ADD CONSTRAINT "completion_dispute_admin_cases_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."completion_dispute_history"
    ADD CONSTRAINT "completion_dispute_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_match_id_key" UNIQUE ("match_id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."facilities"
    ADD CONSTRAINT "facilities_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."facilities"
    ADD CONSTRAINT "facilities_user_id_key" UNIQUE ("user_id");



ALTER TABLE ONLY "public"."favorites"
    ADD CONSTRAINT "favorites_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."favorites"
    ADD CONSTRAINT "favorites_user_id_target_user_id_key" UNIQUE ("user_id", "target_user_id");



ALTER TABLE ONLY "public"."function_backup_20261104"
    ADD CONSTRAINT "function_backup_20261104_pkey" PRIMARY KEY ("function_signature");



ALTER TABLE ONLY "public"."idempotency_operations"
    ADD CONSTRAINT "idempotency_operations_pkey" PRIMARY KEY ("operation_id");



ALTER TABLE ONLY "public"."inquiries"
    ADD CONSTRAINT "inquiries_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."lesson_applications"
    ADD CONSTRAINT "lesson_applications_lesson_offer_id_applicant_performer_id_key" UNIQUE ("lesson_offer_id", "applicant_performer_id");



ALTER TABLE ONLY "public"."lesson_applications"
    ADD CONSTRAINT "lesson_applications_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_lesson_application_id_key" UNIQUE ("lesson_application_id");



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."lesson_offers"
    ADD CONSTRAINT "lesson_offers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."line_notification_outbox"
    ADD CONSTRAINT "line_notification_outbox_event_key_key" UNIQUE ("event_key");



ALTER TABLE ONLY "public"."line_notification_outbox"
    ADD CONSTRAINT "line_notification_outbox_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."line_registration_history"
    ADD CONSTRAINT "line_registration_history_line_user_id_hash_key" UNIQUE ("line_user_id_hash");



ALTER TABLE ONLY "public"."line_registration_history"
    ADD CONSTRAINT "line_registration_history_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_match_id_key" UNIQUE ("match_id");



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_application_id_key" UNIQUE ("application_id");



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_feature_settings"
    ADD CONSTRAINT "payment_feature_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_orders"
    ADD CONSTRAINT "payment_orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_orders"
    ADD CONSTRAINT "payment_orders_stripe_checkout_session_id_key" UNIQUE ("stripe_checkout_session_id");



ALTER TABLE ONLY "public"."performance_requests"
    ADD CONSTRAINT "performance_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."performers"
    ADD CONSTRAINT "performers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."performers"
    ADD CONSTRAINT "performers_user_id_key" UNIQUE ("user_id");



ALTER TABLE ONLY "public"."reviews"
    ADD CONSTRAINT "reviews_match_id_reviewer_id_key" UNIQUE ("match_id", "reviewer_id");



ALTER TABLE ONLY "public"."reviews"
    ADD CONSTRAINT "reviews_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stripe_payment_incident_actions"
    ADD CONSTRAINT "stripe_payment_incident_actions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stripe_payment_incidents"
    ADD CONSTRAINT "stripe_payment_incidents_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stripe_webhook_events"
    ADD CONSTRAINT "stripe_webhook_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stripe_webhook_events"
    ADD CONSTRAINT "stripe_webhook_events_stripe_event_id_key" UNIQUE ("stripe_event_id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_line_user_id_key" UNIQUE ("line_user_id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");



CREATE INDEX "application_attempts_expiry_idx" ON "public"."application_attempts" USING "btree" ("expires_at", "id") WHERE ("status" = 'pending'::"text");



CREATE UNIQUE INDEX "application_attempts_one_attempt_per_match_idx" ON "public"."application_attempts" USING "btree" ("match_id") WHERE ("match_id" IS NOT NULL);



CREATE UNIQUE INDEX "application_attempts_one_pending_per_application_idx" ON "public"."application_attempts" USING "btree" ("application_id") WHERE ("status" = 'pending'::"text");



CREATE INDEX "application_attempts_request_idx" ON "public"."application_attempts" USING "btree" ("request_id", "status", "started_at" DESC);



CREATE UNIQUE INDEX "applications_request_band_key" ON "public"."applications" USING "btree" ("request_id", "band_id") WHERE ("band_id" IS NOT NULL);



CREATE UNIQUE INDEX "applications_request_performer_personal_key" ON "public"."applications" USING "btree" ("request_id", "performer_id") WHERE ("band_id" IS NULL);



CREATE UNIQUE INDEX "band_invitations_pending_unique" ON "public"."band_invitations" USING "btree" ("band_id", "invitee_performer_id") WHERE ("status" = 'pending'::"text");



CREATE INDEX "coin_transactions_band_id_idx" ON "public"."coin_transactions" USING "btree" ("band_id");



CREATE INDEX "coin_transactions_lesson_application_id_idx" ON "public"."coin_transactions" USING "btree" ("lesson_application_id") WHERE ("lesson_application_id" IS NOT NULL);



CREATE INDEX "coin_transactions_match_id_idx" ON "public"."coin_transactions" USING "btree" ("match_id");



CREATE INDEX "coin_transactions_request_id_idx" ON "public"."coin_transactions" USING "btree" ("request_id");



CREATE UNIQUE INDEX "coin_transactions_source_transaction_id_uidx" ON "public"."coin_transactions" USING "btree" ("source_transaction_id") WHERE ("source_transaction_id" IS NOT NULL);



CREATE INDEX "coin_transactions_user_created_at_idx" ON "public"."coin_transactions" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "idempotency_operations_actor_created_idx" ON "public"."idempotency_operations" USING "btree" ("actor_user_id", "created_at" DESC);



CREATE INDEX "idx_applications_band_request" ON "public"."applications" USING "btree" ("band_id", "request_id") WHERE ("band_id" IS NOT NULL);



CREATE INDEX "idx_band_invitations_band_status" ON "public"."band_invitations" USING "btree" ("band_id", "status");



CREATE INDEX "idx_band_invitations_invitee_status" ON "public"."band_invitations" USING "btree" ("invitee_performer_id", "status");



CREATE INDEX "idx_band_members_band_status" ON "public"."band_members" USING "btree" ("band_id", "status");



CREATE INDEX "idx_band_members_performer_status" ON "public"."band_members" USING "btree" ("performer_id", "status");



CREATE INDEX "idx_band_messages_band_created" ON "public"."band_messages" USING "btree" ("band_id", "created_at");



CREATE INDEX "idx_band_messages_sender_created" ON "public"."band_messages" USING "btree" ("sender_performer_id", "created_at");



CREATE INDEX "idx_dispute_admin_actions_case_created" ON "public"."completion_dispute_admin_actions" USING "btree" ("case_id", "created_at" DESC);



CREATE UNIQUE INDEX "idx_dispute_admin_cases_one_open_per_match" ON "public"."completion_dispute_admin_cases" USING "btree" ("match_id") WHERE ("status" = 'in_progress'::"text");



CREATE INDEX "idx_dispute_admin_cases_status_created" ON "public"."completion_dispute_admin_cases" USING "btree" ("status", "created_at" DESC);



CREATE INDEX "idx_lesson_applications_applicant" ON "public"."lesson_applications" USING "btree" ("applicant_performer_id", "created_at" DESC);



CREATE INDEX "idx_lesson_applications_offer_status" ON "public"."lesson_applications" USING "btree" ("lesson_offer_id", "status");



CREATE INDEX "idx_lesson_fee_snapshots_offer" ON "public"."lesson_fee_snapshots" USING "btree" ("lesson_offer_id");



CREATE INDEX "idx_lesson_offers_performer" ON "public"."lesson_offers" USING "btree" ("performer_id");



CREATE INDEX "idx_lesson_offers_status_created" ON "public"."lesson_offers" USING "btree" ("status", "created_at" DESC);



CREATE INDEX "idx_match_fee_snapshots_request" ON "public"."match_fee_snapshots" USING "btree" ("request_id");



CREATE INDEX "idx_matches_band_request" ON "public"."matches" USING "btree" ("band_id", "request_id") WHERE ("band_id" IS NOT NULL);



CREATE INDEX "inquiries_status_created_at_idx" ON "public"."inquiries" USING "btree" ("status", "created_at" DESC);



CREATE INDEX "inquiries_user_created_at_idx" ON "public"."inquiries" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "line_notification_outbox_ready_idx" ON "public"."line_notification_outbox" USING "btree" ("available_at", "created_at") WHERE ("status" = ANY (ARRAY['pending'::"text", 'processing'::"text"]));



CREATE INDEX "messages_conversation_id_created_at_idx" ON "public"."messages" USING "btree" ("conversation_id", "created_at");



CREATE UNIQUE INDEX "payment_orders_coin_request_key_uidx" ON "public"."payment_orders" USING "btree" ("payer_user_id", "request_key") WHERE ("request_key" IS NOT NULL);



CREATE UNIQUE INDEX "payment_orders_one_pending_coin_purchase_per_user_idx" ON "public"."payment_orders" USING "btree" ("payer_user_id") WHERE (("payment_type" = 'coin_purchase'::"text") AND ("status" = 'pending'::"text"));



CREATE INDEX "payment_orders_payer_created_idx" ON "public"."payment_orders" USING "btree" ("payer_user_id", "created_at" DESC);



CREATE INDEX "payment_orders_status_created_idx" ON "public"."payment_orders" USING "btree" ("status", "created_at");



CREATE UNIQUE INDEX "payment_orders_stripe_payment_intent_uidx" ON "public"."payment_orders" USING "btree" ("stripe_payment_intent_id") WHERE ("stripe_payment_intent_id" IS NOT NULL);



CREATE INDEX "stripe_payment_incident_actions_incident_created_idx" ON "public"."stripe_payment_incident_actions" USING "btree" ("incident_id", "created_at");



CREATE UNIQUE INDEX "stripe_payment_incidents_order_type_uidx" ON "public"."stripe_payment_incidents" USING "btree" ("payment_order_id", "incident_type");



CREATE INDEX "stripe_payment_incidents_status_created_idx" ON "public"."stripe_payment_incidents" USING "btree" ("resolution_status", "created_at" DESC);



CREATE INDEX "stripe_webhook_events_processing_started_idx" ON "public"."stripe_webhook_events" USING "btree" ("processing_started_at") WHERE ("processing_status" = 'processing'::"text");



CREATE OR REPLACE TRIGGER "trg_apply_application_attempt_snapshot_to_match" BEFORE INSERT ON "public"."matches" FOR EACH ROW EXECUTE FUNCTION "public"."apply_application_attempt_snapshot_to_match"();



CREATE OR REPLACE TRIGGER "trg_capture_application_attempt_participants" BEFORE INSERT ON "public"."application_attempts" FOR EACH ROW EXECUTE FUNCTION "public"."capture_application_attempt_participant_snapshot"();



CREATE OR REPLACE TRIGGER "trg_claim_application_attempt_participants" AFTER INSERT ON "public"."application_attempts" FOR EACH ROW EXECUTE FUNCTION "public"."claim_application_attempt_participants"();



CREATE OR REPLACE TRIGGER "trg_enqueue_application_attempt_line_notifications" AFTER INSERT ON "public"."application_attempts" FOR EACH ROW EXECUTE FUNCTION "public"."enqueue_application_attempt_line_notifications"();



CREATE OR REPLACE TRIGGER "trg_enqueue_match_established_line_notifications" AFTER INSERT ON "public"."matches" FOR EACH ROW EXECUTE FUNCTION "public"."enqueue_match_established_line_notifications"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."admin_announcements" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."application_attempts" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."application_band_trade_history" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."application_participant_claims" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."applications" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."band_invitations" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."band_members" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."band_messages" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."bands" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."coin_rate_settings" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."coin_transactions" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."completion_dispute_admin_actions" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."completion_dispute_admin_cases" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."completion_dispute_history" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."conversations" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."facilities" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."favorites" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."function_backup_20261104" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."idempotency_operations" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."inquiries" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."lesson_applications" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."lesson_offers" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."line_notification_outbox" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."line_registration_history" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."matches" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."messages" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."payment_feature_settings" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."payment_orders" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."performance_requests" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."performers" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."reviews" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."stripe_payment_incident_actions" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."stripe_payment_incidents" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."stripe_webhook_events" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_global_mutation_gate" BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE ON "public"."users" FOR EACH STATEMENT EXECUTE FUNCTION "public"."acquire_global_mutation_gate_trigger"();



CREATE OR REPLACE TRIGGER "trg_guard_stripe_payment_incident_event_ordering" BEFORE INSERT OR UPDATE OF "incident_type", "details", "stripe_event_created", "stripe_event_id" ON "public"."stripe_payment_incidents" FOR EACH ROW EXECUTE FUNCTION "public"."guard_stripe_payment_incident_event_ordering"();



CREATE OR REPLACE TRIGGER "trg_prevent_application_attempt_snapshot_mutation" BEFORE UPDATE ON "public"."application_attempts" FOR EACH ROW EXECUTE FUNCTION "public"."prevent_application_attempt_snapshot_mutation"();



CREATE OR REPLACE TRIGGER "trg_prevent_disputed_match_cancellation" BEFORE UPDATE OF "status", "performance_status" ON "public"."matches" FOR EACH ROW EXECUTE FUNCTION "public"."prevent_disputed_match_cancellation"();



CREATE OR REPLACE TRIGGER "trg_prevent_match_participant_snapshot_mutation" BEFORE UPDATE ON "public"."matches" FOR EACH ROW EXECUTE FUNCTION "public"."prevent_match_participant_snapshot_mutation"();



CREATE OR REPLACE TRIGGER "users_initial_coin_balance" BEFORE INSERT ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."set_initial_coin_balance"();



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id");



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id");



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_payer_user_id_fkey" FOREIGN KEY ("payer_user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."application_attempts"
    ADD CONSTRAINT "application_attempts_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."application_band_trade_history"
    ADD CONSTRAINT "application_band_trade_history_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_band_trade_history"
    ADD CONSTRAINT "application_band_trade_history_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_band_trade_history"
    ADD CONSTRAINT "application_band_trade_history_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_participant_claims"
    ADD CONSTRAINT "application_participant_claims_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_participant_claims"
    ADD CONSTRAINT "application_participant_claims_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_participant_claims"
    ADD CONSTRAINT "application_participant_claims_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."application_participant_claims"
    ADD CONSTRAINT "application_participant_claims_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."applications"
    ADD CONSTRAINT "applications_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."applications"
    ADD CONSTRAINT "applications_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."applications"
    ADD CONSTRAINT "applications_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."band_invitations"
    ADD CONSTRAINT "band_invitations_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."band_invitations"
    ADD CONSTRAINT "band_invitations_invitee_performer_id_fkey" FOREIGN KEY ("invitee_performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."band_invitations"
    ADD CONSTRAINT "band_invitations_inviter_performer_id_fkey" FOREIGN KEY ("inviter_performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."band_members"
    ADD CONSTRAINT "band_members_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."band_members"
    ADD CONSTRAINT "band_members_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."band_messages"
    ADD CONSTRAINT "band_messages_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."band_messages"
    ADD CONSTRAINT "band_messages_sender_performer_id_fkey" FOREIGN KEY ("sender_performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."bands"
    ADD CONSTRAINT "bands_created_by_performer_id_fkey" FOREIGN KEY ("created_by_performer_id") REFERENCES "public"."performers"("id");



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_created_by_user_id_fkey" FOREIGN KEY ("created_by_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_lesson_application_id_fkey" FOREIGN KEY ("lesson_application_id") REFERENCES "public"."lesson_applications"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_review_id_fkey" FOREIGN KEY ("review_id") REFERENCES "public"."reviews"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_source_transaction_id_fkey" FOREIGN KEY ("source_transaction_id") REFERENCES "public"."coin_transactions"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."coin_transactions"
    ADD CONSTRAINT "coin_transactions_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."completion_dispute_admin_actions"
    ADD CONSTRAINT "completion_dispute_admin_actions_case_id_fkey" FOREIGN KEY ("case_id") REFERENCES "public"."completion_dispute_admin_cases"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."completion_dispute_admin_cases"
    ADD CONSTRAINT "completion_dispute_admin_cases_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."completion_dispute_history"
    ADD CONSTRAINT "completion_dispute_history_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id");



ALTER TABLE ONLY "public"."conversations"
    ADD CONSTRAINT "conversations_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."facilities"
    ADD CONSTRAINT "facilities_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."favorites"
    ADD CONSTRAINT "favorites_target_user_id_fkey" FOREIGN KEY ("target_user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."favorites"
    ADD CONSTRAINT "favorites_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."idempotency_operations"
    ADD CONSTRAINT "idempotency_operations_actor_user_id_fkey" FOREIGN KEY ("actor_user_id") REFERENCES "public"."users"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."inquiries"
    ADD CONSTRAINT "inquiries_replied_by_user_id_fkey" FOREIGN KEY ("replied_by_user_id") REFERENCES "public"."users"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."inquiries"
    ADD CONSTRAINT "inquiries_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."lesson_applications"
    ADD CONSTRAINT "lesson_applications_applicant_performer_id_fkey" FOREIGN KEY ("applicant_performer_id") REFERENCES "public"."performers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."lesson_applications"
    ADD CONSTRAINT "lesson_applications_lesson_offer_id_fkey" FOREIGN KEY ("lesson_offer_id") REFERENCES "public"."lesson_offers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_coin_transaction_id_fkey" FOREIGN KEY ("coin_transaction_id") REFERENCES "public"."coin_transactions"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_lesson_application_id_fkey" FOREIGN KEY ("lesson_application_id") REFERENCES "public"."lesson_applications"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_lesson_offer_id_fkey" FOREIGN KEY ("lesson_offer_id") REFERENCES "public"."lesson_offers"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."lesson_fee_snapshots"
    ADD CONSTRAINT "lesson_fee_snapshots_payer_user_id_fkey" FOREIGN KEY ("payer_user_id") REFERENCES "public"."users"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."lesson_offers"
    ADD CONSTRAINT "lesson_offers_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_coin_transaction_id_fkey" FOREIGN KEY ("coin_transaction_id") REFERENCES "public"."coin_transactions"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_payer_user_id_fkey" FOREIGN KEY ("payer_user_id") REFERENCES "public"."users"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."match_fee_snapshots"
    ADD CONSTRAINT "match_fee_snapshots_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_application_id_fkey" FOREIGN KEY ("application_id") REFERENCES "public"."applications"("id") DEFERRABLE INITIALLY DEFERRED;



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_band_id_fkey" FOREIGN KEY ("band_id") REFERENCES "public"."bands"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_performer_id_fkey" FOREIGN KEY ("performer_id") REFERENCES "public"."performers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."matches"
    ADD CONSTRAINT "matches_request_id_fkey" FOREIGN KEY ("request_id") REFERENCES "public"."performance_requests"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_conversation_id_fkey" FOREIGN KEY ("conversation_id") REFERENCES "public"."conversations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."payment_orders"
    ADD CONSTRAINT "payment_orders_payer_user_id_fkey" FOREIGN KEY ("payer_user_id") REFERENCES "public"."users"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."performance_requests"
    ADD CONSTRAINT "performance_requests_facility_id_fkey" FOREIGN KEY ("facility_id") REFERENCES "public"."facilities"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."performers"
    ADD CONSTRAINT "performers_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."reviews"
    ADD CONSTRAINT "reviews_match_id_fkey" FOREIGN KEY ("match_id") REFERENCES "public"."matches"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."reviews"
    ADD CONSTRAINT "reviews_reviewee_id_fkey" FOREIGN KEY ("reviewee_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."reviews"
    ADD CONSTRAINT "reviews_reviewer_id_fkey" FOREIGN KEY ("reviewer_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."stripe_payment_incident_actions"
    ADD CONSTRAINT "stripe_payment_incident_actions_incident_id_fkey" FOREIGN KEY ("incident_id") REFERENCES "public"."stripe_payment_incidents"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."stripe_payment_incidents"
    ADD CONSTRAINT "stripe_payment_incidents_payment_order_id_fkey" FOREIGN KEY ("payment_order_id") REFERENCES "public"."payment_orders"("id") ON DELETE RESTRICT;



ALTER TABLE "public"."admin_announcements" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."application_attempts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."application_band_trade_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."application_participant_claims" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."applications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."band_invitations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."band_members" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."band_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."bands" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coin_rate_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coin_transactions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."completion_dispute_admin_actions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."completion_dispute_admin_cases" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."completion_dispute_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."conversations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."facilities" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."favorites" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."function_backup_20261104" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."idempotency_operations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."inquiries" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."lesson_applications" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."lesson_fee_snapshots" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."lesson_offers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."line_notification_outbox" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."line_registration_history" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."match_fee_snapshots" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."matches" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."payment_feature_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."payment_orders" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."performance_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."performers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."reviews" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stripe_payment_incident_actions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stripe_payment_incidents" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stripe_webhook_events" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;


GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";



REVOKE ALL ON FUNCTION "public"."accept_application_with_coins"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."accept_application_with_coins"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."accept_application_with_coins_pre_reward_fee_v48"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."accept_application_with_coins_pre_reward_fee_v48"("p_request_id" "uuid", "p_application_id" "uuid", "p_facility_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."accept_direct_invitation_atomic"("p_application_id" "uuid", "p_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."accept_direct_invitation_atomic"("p_application_id" "uuid", "p_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."accept_direct_invitation_atomic_pre_reward_fee_v48"("p_application_id" "uuid", "p_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."accept_direct_invitation_atomic_pre_reward_fee_v48"("p_application_id" "uuid", "p_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."acquire_global_mutation_gate_trigger"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."acquire_global_mutation_gate_trigger"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_grant_coins"("p_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_created_by_user_id" "uuid", "p_idempotency_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_grant_coins"("p_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_created_by_user_id" "uuid", "p_idempotency_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."agree_completion_dispute"("p_match_id" "uuid", "p_side" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."agree_completion_dispute"("p_match_id" "uuid", "p_side" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_application_attempt_snapshot_to_match"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."apply_to_lesson_offer"("p_lesson_offer_id" "uuid", "p_applicant_performer_id" "uuid", "p_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_to_lesson_offer"("p_lesson_offer_id" "uuid", "p_applicant_performer_id" "uuid", "p_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_to_performance_request"("p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text", "p_attempt_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_to_performance_request"("p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text", "p_attempt_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_to_performance_request_as_band"("p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_to_performance_request_as_band"("p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."cancel_event_request_with_refund"("p_request_id" "uuid", "p_facility_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."cancel_event_request_with_refund"("p_request_id" "uuid", "p_facility_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."cancel_event_request_with_refund_internal"("p_request_id" "uuid", "p_facility_id" "uuid", "p_allow_closed" boolean) FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."cancel_lesson_application_with_refund"("p_lesson_application_id" "uuid", "p_actor_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."cancel_lesson_application_with_refund"("p_lesson_application_id" "uuid", "p_actor_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."cancel_match_with_direct_invite_refund"("p_match_id" "uuid", "p_facility_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."cancel_match_with_direct_invite_refund"("p_match_id" "uuid", "p_facility_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."capture_application_attempt_participant_snapshot"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."charge_event_match_transaction_fee_at_match"("p_match_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."charge_event_match_transaction_fee_at_match"("p_match_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."charge_performance_reward_fee_at_match"("p_match_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."charge_performance_reward_fee_at_match"("p_match_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_application_attempt_participants"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."claim_line_notification_outbox"("p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_line_notification_outbox"("p_limit" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_stripe_webhook_event"("p_stripe_event_id" "text", "p_event_type" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_stripe_webhook_event"("p_stripe_event_id" "text", "p_event_type" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_line_notification_outbox"("p_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_line_notification_outbox"("p_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_match_with_fee"("p_match_id" "uuid", "p_completion_mode" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_match_with_fee"("p_match_id" "uuid", "p_completion_mode" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_stripe_coin_purchase"("p_order_id" "uuid", "p_checkout_session_id" "text", "p_payment_intent_id" "text", "p_paid_amount" integer, "p_currency" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_stripe_coin_purchase"("p_order_id" "uuid", "p_checkout_session_id" "text", "p_payment_intent_id" "text", "p_paid_amount" integer, "p_currency" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."configured_coin_fee"("p_transaction_type" "text", "p_default_amount" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."configured_coin_fee"("p_transaction_type" "text", "p_default_amount" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."configured_lesson_fee"("p_lesson_fee" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."configured_lesson_fee"("p_lesson_fee" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_band_with_leader"("p_performer_id" "uuid", "p_name" "text", "p_description" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_band_with_leader"("p_performer_id" "uuid", "p_name" "text", "p_description" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_facility_invitation_with_coins"("p_facility_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_facility_invitation_with_coins"("p_facility_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_lesson_offer"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_lesson_offer"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_lesson_offer_with_levels"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_lesson_offer_with_levels"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_lesson_offer_with_levels_and_address"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[], "p_address" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_lesson_offer_with_levels_and_address"("p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[], "p_address" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_review_with_reward"("p_match_id" "uuid", "p_reviewer_id" "uuid", "p_reviewee_id" "uuid", "p_rating" integer, "p_comment" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_review_with_reward"("p_match_id" "uuid", "p_reviewer_id" "uuid", "p_reviewee_id" "uuid", "p_rating" integer, "p_comment" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."delete_open_performance_request_atomic"("p_request_id" "uuid", "p_facility_id" "uuid", "p_line_user_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."delete_open_performance_request_atomic"("p_request_id" "uuid", "p_facility_id" "uuid", "p_line_user_id" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."digest"("data" "text", "type" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."digest"("data" "text", "type" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."digest"("data" "text", "type" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."disband_band"("p_band_id" "uuid", "p_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."disband_band"("p_band_id" "uuid", "p_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."enqueue_application_attempt_line_notifications"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."enqueue_application_attempt_line_notifications"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."enqueue_line_notification"("p_event_key" "text", "p_recipient_line_user_id" "text", "p_text" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."enqueue_line_notification"("p_event_key" "text", "p_recipient_line_user_id" "text", "p_text" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."enqueue_match_established_line_notifications"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."enqueue_match_established_line_notifications"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."expire_pending_application_attempts"("p_limit" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."expire_pending_application_attempts"("p_limit" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."guard_stripe_payment_incident_event_ordering"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."guard_stripe_payment_incident_event_ordering"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."manage_completion_dispute_case"("p_case_id" "uuid", "p_admin_line_user_id" "text", "p_action_type" "text", "p_note" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."manage_completion_dispute_case"("p_case_id" "uuid", "p_admin_line_user_id" "text", "p_action_type" "text", "p_note" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."manage_stripe_payment_incident"("p_incident_id" "uuid", "p_admin_line_user_id" "text", "p_action" "text", "p_note" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."manage_stripe_payment_incident"("p_incident_id" "uuid", "p_admin_line_user_id" "text", "p_action" "text", "p_note" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."prevent_application_attempt_snapshot_mutation"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."prevent_disputed_match_cancellation"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."prevent_disputed_match_cancellation"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."prevent_match_participant_snapshot_mutation"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."record_stripe_payment_incident_ordered"("p_order_id" "uuid", "p_payment_intent_id" "text", "p_processing_event_id" "text", "p_processing_token" "uuid", "p_event_created" bigint, "p_event_type" "text", "p_incident_type" "text", "p_actual_amount" bigint, "p_actual_currency" "text", "p_object_id" "text", "p_object_status" "text", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_stripe_payment_incident_ordered"("p_order_id" "uuid", "p_payment_intent_id" "text", "p_processing_event_id" "text", "p_processing_token" "uuid", "p_event_created" bigint, "p_event_type" "text", "p_incident_type" "text", "p_actual_amount" bigint, "p_actual_currency" "text", "p_object_id" "text", "p_object_status" "text", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."refund_coin_transaction"("p_source_transaction_id" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."refund_coin_transaction"("p_source_transaction_id" "uuid", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_completion_dispute"("p_match_id" "uuid", "p_disputed_by" "text", "p_reason" "text", "p_user_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_completion_dispute"("p_match_id" "uuid", "p_disputed_by" "text", "p_reason" "text", "p_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."reject_direct_invitation_with_refund"("p_application_id" "uuid", "p_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."reject_direct_invitation_with_refund"("p_application_id" "uuid", "p_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."reject_direct_invitation_with_refund_for_withdrawal"("p_application_id" "uuid", "p_performer_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."reject_direct_invitation_with_refund_for_withdrawal"("p_application_id" "uuid", "p_performer_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."respond_to_band_invitation"("p_invitation_id" "uuid", "p_performer_id" "uuid", "p_decision" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."respond_to_band_invitation"("p_invitation_id" "uuid", "p_performer_id" "uuid", "p_decision" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."retry_line_notification_outbox"("p_id" "uuid", "p_error" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."retry_line_notification_outbox"("p_id" "uuid", "p_error" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."set_initial_coin_balance"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."set_initial_coin_balance"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."spend_coins"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."spend_coins"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."spend_coins_legacy"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."spend_coins_legacy"("p_user_id" "uuid", "p_amount" integer, "p_transaction_type" "text", "p_description" "text", "p_idempotency_key" "text", "p_request_id" "uuid", "p_application_id" "uuid", "p_match_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."submit_band_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_band_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_performer_id" "uuid", "p_band_id" "uuid", "p_request_id" "uuid", "p_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."submit_personal_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_personal_application_idempotent"("p_operation_id" "uuid", "p_user_id" "uuid", "p_request_id" "uuid", "p_performer_id" "uuid", "p_message" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."transfer_band_coins"("p_band_id" "uuid", "p_sender_user_id" "uuid", "p_recipient_user_id" "uuid", "p_amount" integer, "p_description" "text", "p_idempotency_key" "text") FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."update_band_profile"("p_band_id" "uuid", "p_performer_id" "uuid", "p_name" "text", "p_description" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."update_band_profile"("p_band_id" "uuid", "p_performer_id" "uuid", "p_name" "text", "p_description" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."update_lesson_offer_with_levels"("p_offer_id" "uuid", "p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."update_lesson_offer_with_levels"("p_offer_id" "uuid", "p_performer_id" "uuid", "p_title" "text", "p_description" "text", "p_instruments" "text"[], "p_genres" "text"[], "p_area" "text", "p_lesson_date" "date", "p_start_time" time without time zone, "p_end_time" time without time zone, "p_lesson_fee" integer, "p_capacity" integer, "p_target_levels" "text"[]) TO "service_role";



REVOKE ALL ON FUNCTION "public"."withdraw_user_account"("p_line_user_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."withdraw_user_account"("p_line_user_id" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."withdraw_user_account_with_notification_outbox"("p_line_user_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."withdraw_user_account_with_notification_outbox"("p_line_user_id" "text") TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."admin_announcements" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."admin_announcements" TO "authenticated";
GRANT ALL ON TABLE "public"."admin_announcements" TO "service_role";



GRANT ALL ON TABLE "public"."application_attempts" TO "service_role";



GRANT ALL ON TABLE "public"."application_band_trade_history" TO "service_role";



GRANT ALL ON TABLE "public"."application_participant_claims" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."applications" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."applications" TO "authenticated";
GRANT ALL ON TABLE "public"."applications" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_invitations" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_invitations" TO "authenticated";
GRANT ALL ON TABLE "public"."band_invitations" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_members" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_members" TO "authenticated";
GRANT ALL ON TABLE "public"."band_members" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_messages" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."band_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."band_messages" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."bands" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."bands" TO "authenticated";
GRANT ALL ON TABLE "public"."bands" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."coin_rate_settings" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."coin_rate_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."coin_rate_settings" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."coin_transactions" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."coin_transactions" TO "authenticated";
GRANT ALL ON TABLE "public"."coin_transactions" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_admin_actions" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_admin_actions" TO "authenticated";
GRANT ALL ON TABLE "public"."completion_dispute_admin_actions" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_admin_cases" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_admin_cases" TO "authenticated";
GRANT ALL ON TABLE "public"."completion_dispute_admin_cases" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_history" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."completion_dispute_history" TO "authenticated";
GRANT ALL ON TABLE "public"."completion_dispute_history" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."conversations" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."conversations" TO "authenticated";
GRANT ALL ON TABLE "public"."conversations" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."facilities" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."facilities" TO "authenticated";
GRANT ALL ON TABLE "public"."facilities" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."favorites" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."favorites" TO "authenticated";
GRANT ALL ON TABLE "public"."favorites" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."function_backup_20261104" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."function_backup_20261104" TO "authenticated";
GRANT ALL ON TABLE "public"."function_backup_20261104" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."idempotency_operations" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."idempotency_operations" TO "authenticated";
GRANT ALL ON TABLE "public"."idempotency_operations" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."inquiries" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."inquiries" TO "authenticated";
GRANT ALL ON TABLE "public"."inquiries" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."lesson_applications" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."lesson_applications" TO "authenticated";
GRANT ALL ON TABLE "public"."lesson_applications" TO "service_role";



GRANT ALL ON TABLE "public"."lesson_fee_snapshots" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."lesson_offers" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."lesson_offers" TO "authenticated";
GRANT ALL ON TABLE "public"."lesson_offers" TO "service_role";



GRANT ALL ON TABLE "public"."line_notification_outbox" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."line_registration_history" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."line_registration_history" TO "authenticated";
GRANT ALL ON TABLE "public"."line_registration_history" TO "service_role";



GRANT ALL ON TABLE "public"."match_fee_snapshots" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."matches" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."matches" TO "authenticated";
GRANT ALL ON TABLE "public"."matches" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."messages" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."messages" TO "authenticated";
GRANT ALL ON TABLE "public"."messages" TO "service_role";



GRANT ALL ON TABLE "public"."payment_feature_settings" TO "service_role";



GRANT ALL ON TABLE "public"."payment_orders" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."performance_requests" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."performance_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."performance_requests" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."performers" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."performers" TO "authenticated";
GRANT ALL ON TABLE "public"."performers" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."reviews" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."reviews" TO "authenticated";
GRANT ALL ON TABLE "public"."reviews" TO "service_role";



GRANT ALL ON TABLE "public"."stripe_payment_incident_actions" TO "service_role";



GRANT ALL ON TABLE "public"."stripe_payment_incidents" TO "service_role";



GRANT ALL ON TABLE "public"."stripe_webhook_events" TO "service_role";



GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "anon";
GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT REFERENCES,TRIGGER,TRUNCATE,MAINTAIN ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";







