
BEGIN;

-- Serialize with the existing global mutation-gate maintenance lock.
SELECT pg_advisory_xact_lock(2147483000, 20261116);

-- ------------------------------------------------------------
-- 1. Fail-closed preflight
-- ------------------------------------------------------------

DO $$
DECLARE
  v_missing text;
BEGIN
  IF to_regprocedure('public.acquire_global_mutation_gate_trigger()') IS NULL THEN
    RAISE EXCEPTION
      'Required global mutation gate function is missing';
  END IF;

  IF to_regclass('public.performance_requests') IS NULL
     OR to_regclass('public.applications') IS NULL
     OR to_regclass('public.matches') IS NULL
     OR to_regclass('public.application_attempts') IS NULL
     OR to_regclass('public.application_band_trade_history') IS NULL
     OR to_regclass('public.application_participant_claims') IS NULL
     OR to_regclass('public.coin_transactions') IS NULL
     OR to_regclass('public.match_fee_snapshots') IS NULL
     OR to_regclass('public.facilities') IS NULL
     OR to_regclass('public.users') IS NULL THEN
    RAISE EXCEPTION
      'A required performance-request dependency table is missing';
  END IF;

  SELECT string_agg(required.column_name, ', ')
  INTO v_missing
  FROM (
    VALUES
      ('performance_requests', 'id'),
      ('performance_requests', 'facility_id'),
      ('performance_requests', 'status'),
      ('performance_requests', 'application_deadline'),
      ('applications', 'request_id'),
      ('matches', 'request_id'),
      ('application_attempts', 'request_id'),
      ('application_band_trade_history', 'request_id'),
      ('application_participant_claims', 'request_id'),
      ('coin_transactions', 'request_id'),
      ('match_fee_snapshots', 'request_id'),
      ('facilities', 'id'),
      ('facilities', 'user_id'),
      ('users', 'id'),
      ('users', 'account_status'),
      ('users', 'line_user_id')
  ) AS required(table_name, column_name)
  WHERE NOT EXISTS (
    SELECT 1
    FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = required.table_name
      AND c.column_name = required.column_name
  );

  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION
      'Required columns are missing: %', v_missing;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'performance_requests'
      AND column_name = 'application_deadline'
      AND data_type = 'date'
  ) THEN
    RAISE EXCEPTION
      'performance_requests.application_deadline must be DATE';
  END IF;
END;
$$;

-- ------------------------------------------------------------
-- 2. Add the soft-delete marker
-- ------------------------------------------------------------

ALTER TABLE public.performance_requests
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'performance_requests'
      AND column_name = 'deleted_at'
      AND data_type = 'timestamp with time zone'
      AND is_nullable = 'YES'
      AND column_default IS NULL
  ) THEN
    RAISE EXCEPTION
      'performance_requests.deleted_at must be nullable TIMESTAMPTZ with no default';
  END IF;
END;
$$;

-- ------------------------------------------------------------
-- 3. Verify the exact reviewed FK graph
-- ------------------------------------------------------------

DO $$
BEGIN
  IF (
    SELECT count(*)
    FROM pg_constraint
    WHERE contype = 'f'
      AND confrelid = 'public.performance_requests'::regclass
  ) <> 7 THEN
    RAISE EXCEPTION
      'Unexpected number of foreign keys referencing performance_requests';
  END IF;

  IF EXISTS (
    WITH expected(child_table, constraint_name, delete_action) AS (
      VALUES
        ('application_attempts',
         'application_attempts_request_id_fkey', 'c'::"char"),
        ('application_band_trade_history',
         'application_band_trade_history_request_id_fkey', 'r'::"char"),
        ('application_participant_claims',
         'application_participant_claims_request_id_fkey', 'r'::"char"),
        ('applications',
         'applications_request_id_fkey', 'c'::"char"),
        ('coin_transactions',
         'coin_transactions_request_id_fkey', 'n'::"char"),
        ('match_fee_snapshots',
         'match_fee_snapshots_request_id_fkey', 'r'::"char"),
        ('matches',
         'matches_request_id_fkey', 'c'::"char")
    )
    SELECT 1
    FROM expected e
    LEFT JOIN pg_class child
      ON child.relname = e.child_table
    LEFT JOIN pg_namespace child_ns
      ON child_ns.oid = child.relnamespace
     AND child_ns.nspname = 'public'
    LEFT JOIN pg_constraint c
      ON c.conrelid = child.oid
     AND c.confrelid = 'public.performance_requests'::regclass
     AND c.conname = e.constraint_name
     AND c.contype = 'f'
    WHERE child_ns.oid IS NULL
       OR c.oid IS NULL
       OR c.convalidated IS DISTINCT FROM true
       OR c.confdeltype IS DISTINCT FROM e.delete_action
       OR c.conkey IS DISTINCT FROM ARRAY[(
         SELECT a.attnum
         FROM pg_attribute a
         WHERE a.attrelid = child.oid
           AND a.attname = 'request_id'
           AND NOT a.attisdropped
       )]::smallint[]
       OR c.confkey IS DISTINCT FROM ARRAY[(
         SELECT a.attnum
         FROM pg_attribute a
         WHERE a.attrelid = 'public.performance_requests'::regclass
           AND a.attname = 'id'
           AND NOT a.attisdropped
       )]::smallint[]
  ) THEN
    RAISE EXCEPTION
      'The reviewed performance_requests FK graph has changed';
  END IF;
END;
$$;

-- ------------------------------------------------------------
-- 4. Ensure the fee-snapshot table has the global mutation gate
-- ------------------------------------------------------------

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    WHERE t.tgrelid = 'public.match_fee_snapshots'::regclass
      AND t.tgname = 'trg_global_mutation_gate'
      AND NOT t.tgisinternal
  ) THEN
    CREATE TRIGGER trg_global_mutation_gate
      BEFORE INSERT OR DELETE OR UPDATE OR TRUNCATE
      ON public.match_fee_snapshots
      FOR EACH STATEMENT
      EXECUTE FUNCTION public.acquire_global_mutation_gate_trigger();
  END IF;
END;
$$;

-- Verify the gate on every table used by the RPC.
DO $$
DECLARE
  v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'performance_requests',
    'applications',
    'matches',
    'application_attempts',
    'application_band_trade_history',
    'application_participant_claims',
    'coin_transactions',
    'match_fee_snapshots',
    'facilities',
    'users'
  ]
  LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM pg_trigger t
      WHERE t.tgrelid = to_regclass('public.' || v_table)
        AND t.tgname = 'trg_global_mutation_gate'
        AND NOT t.tgisinternal
        AND t.tgenabled IN ('O', 'A')
        AND t.tgfoid =
          to_regprocedure('public.acquire_global_mutation_gate_trigger()')
    ) THEN
      RAISE EXCEPTION
        'Global mutation gate is missing or disabled on public.%', v_table;
    END IF;
  END LOOP;
END;
$$;

-- ------------------------------------------------------------
-- 5. Replace the atomic deletion RPC
-- ------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.apply_to_performance_request(p_user_id uuid, p_request_id uuid, p_performer_id uuid, p_message text, p_attempt_id uuid)
 RETURNS TABLE(success boolean, application_id uuid, balance_after integer, error_message text, is_reapply boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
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

  IF NOT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = p_user_id
      AND u.account_status = 'active'
  ) THEN
    RETURN QUERY SELECT false, NULL::uuid, NULL::integer,
      '有効なアカウントが必要です'::text, false;
    RETURN;
  END IF;
-- 入力値確認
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

  IF v_request.deleted_at IS NOT NULL THEN
    RETURN QUERY SELECT
      false, NULL::uuid, NULL::integer,
      U&'\3053\306E\6848\4EF6\306F\524A\9664\3055\308C\3066\3044\308B\305F\3081\5FDC\52DF\3067\304D\307E\305B\3093'::text,
      false;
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
$function$;

CREATE OR REPLACE FUNCTION
  public.delete_open_performance_request_atomic(
    p_request_id uuid,
    p_facility_id uuid,
    p_line_user_id text
  )
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $$
DECLARE
  v_request public.performance_requests%ROWTYPE;
  v_count bigint;
  v_application_count bigint := 0;
  v_attempt_count bigint := 0;
  v_deleted_id uuid;
  v_table text;
  v_is_expired boolean := false;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_request_id IS NULL
     OR p_facility_id IS NULL
     OR NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'invalid_input'
    );
  END IF;

  -- Fail closed if the reviewed FK graph or DELETE-trigger
  -- configuration changes after this migration.
  IF (
    SELECT count(*)
    FROM pg_constraint
    WHERE contype = 'f'
      AND confrelid = 'public.performance_requests'::regclass
  ) <> 7 OR EXISTS (
    WITH expected(child_table, constraint_name, delete_action) AS (
      VALUES
        ('application_attempts',
         'application_attempts_request_id_fkey', 'c'::"char"),
        ('application_band_trade_history',
         'application_band_trade_history_request_id_fkey', 'r'::"char"),
        ('application_participant_claims',
         'application_participant_claims_request_id_fkey', 'r'::"char"),
        ('applications',
         'applications_request_id_fkey', 'c'::"char"),
        ('coin_transactions',
         'coin_transactions_request_id_fkey', 'n'::"char"),
        ('match_fee_snapshots',
         'match_fee_snapshots_request_id_fkey', 'r'::"char"),
        ('matches',
         'matches_request_id_fkey', 'c'::"char")
    )
    SELECT 1
    FROM expected e
    LEFT JOIN pg_class child
      ON child.relname = e.child_table
    LEFT JOIN pg_namespace child_ns
      ON child_ns.oid = child.relnamespace
     AND child_ns.nspname = 'public'
    LEFT JOIN pg_constraint c
      ON c.conrelid = child.oid
     AND c.confrelid = 'public.performance_requests'::regclass
     AND c.conname = e.constraint_name
     AND c.contype = 'f'
    WHERE child_ns.oid IS NULL
       OR c.oid IS NULL
       OR c.convalidated IS DISTINCT FROM true
       OR c.confdeltype IS DISTINCT FROM e.delete_action
       OR c.conkey IS DISTINCT FROM ARRAY[(
         SELECT a.attnum
         FROM pg_attribute a
         WHERE a.attrelid = child.oid
           AND a.attname = 'request_id'
           AND NOT a.attisdropped
       )]::smallint[]
       OR c.confkey IS DISTINCT FROM ARRAY[(
         SELECT a.attnum
         FROM pg_attribute a
         WHERE a.attrelid = 'public.performance_requests'::regclass
           AND a.attname = 'id'
           AND NOT a.attisdropped
       )]::smallint[]
  ) OR EXISTS (
    SELECT 1
    FROM pg_trigger
    WHERE tgrelid = 'public.performance_requests'::regclass
      AND NOT tgisinternal
      AND (tgtype & 8) = 8
      AND NOT (
        tgname = 'trg_global_mutation_gate'
        AND tgfoid =
          to_regprocedure('public.acquire_global_mutation_gate_trigger()')
      )
  ) THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'unreviewed_dependency'
    );
  END IF;

  -- Every participating table must retain its active global gate.
  FOREACH v_table IN ARRAY ARRAY[
    'performance_requests',
    'applications',
    'matches',
    'application_attempts',
    'application_band_trade_history',
    'application_participant_claims',
    'coin_transactions',
    'match_fee_snapshots',
    'facilities',
    'users'
  ]
  LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM pg_trigger t
      WHERE t.tgrelid = to_regclass('public.' || v_table)
        AND t.tgname = 'trg_global_mutation_gate'
        AND NOT t.tgisinternal
        AND t.tgenabled IN ('O', 'A')
        AND t.tgfoid =
          to_regprocedure('public.acquire_global_mutation_gate_trigger()')
    ) THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorCode', 'unreviewed_dependency'
      );
    END IF;
  END LOOP;

  -- Lock the request before checking ownership or dependencies.
  SELECT *
  INTO v_request
  FROM public.performance_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'not_found'
    );
  END IF;

  IF v_request.facility_id IS DISTINCT FROM p_facility_id THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'not_owner'
    );
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.facilities f
    JOIN public.users u ON u.id = f.user_id
    WHERE f.id = p_facility_id
      AND u.account_status = 'active'
      AND u.line_user_id = p_line_user_id
  ) THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'facility_inactive'
    );
  END IF;

  IF v_request.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'already_deleted'
    );
  END IF;

  IF v_request.status IS DISTINCT FROM 'open' THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'not_open'
    );
  END IF;

  -- Count application and application-attempt history.
  -- These records must never be cascade-deleted by this RPC.
  SELECT count(*)
  INTO v_application_count
  FROM public.applications
  WHERE request_id = p_request_id;

  SELECT count(*)
  INTO v_attempt_count
  FROM public.application_attempts
  WHERE request_id = p_request_id;

  -- Block all other history that must prevent deletion,
  -- including matching and financial records.
  SELECT count(*)
  INTO v_count
  FROM public.matches
  WHERE request_id = p_request_id;

  IF v_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'has_matches',
      'count', v_count
    );
  END IF;

  SELECT count(*)
  INTO v_count
  FROM public.application_band_trade_history
  WHERE request_id = p_request_id;

  IF v_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'has_band_trade_history',
      'count', v_count
    );
  END IF;

  SELECT count(*)
  INTO v_count
  FROM public.application_participant_claims
  WHERE request_id = p_request_id;

  IF v_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'has_participant_claims',
      'count', v_count
    );
  END IF;

  SELECT count(*)
  INTO v_count
  FROM public.coin_transactions
  WHERE request_id = p_request_id;

  IF v_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'has_coin_transactions',
      'count', v_count
    );
  END IF;

  SELECT count(*)
  INTO v_count
  FROM public.match_fee_snapshots
  WHERE request_id = p_request_id;

  IF v_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'has_fee_snapshots',
      'count', v_count
    );
  END IF;

  -- If application or attempt history exists, only an expired
  -- request may be hidden. No child history is physically deleted.
  IF v_application_count > 0 OR v_attempt_count > 0 THEN

    v_is_expired :=
      v_request.application_deadline IS NOT NULL
      AND v_request.application_deadline
        < (now() AT TIME ZONE 'Asia/Tokyo')::date;

    IF NOT v_is_expired THEN
      IF v_application_count > 0 THEN
        RETURN jsonb_build_object(
          'success', false,
          'errorCode', 'has_applications',
          'count', v_application_count
        );
      END IF;

      RETURN jsonb_build_object(
        'success', false,
        'errorCode', 'has_application_attempts',
        'count', v_attempt_count
      );
    END IF;

    UPDATE public.performance_requests
    SET deleted_at = now()
    WHERE id = p_request_id
      AND facility_id = p_facility_id
      AND status = 'open'
      AND deleted_at IS NULL
    RETURNING id INTO v_deleted_id;

    IF v_deleted_id IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'errorCode', 'soft_delete_compare_and_set_failed'
      );
    END IF;

    RETURN jsonb_build_object(
      'success', true,
      'deletedRequestId', v_deleted_id,
      'softDeleted', true
    );
  END IF;

  -- No application or attempt history exists.
  -- All other dependency tables were already checked above.
  -- Physical deletion is therefore permitted.
  DELETE FROM public.performance_requests
  WHERE id = p_request_id
    AND facility_id = p_facility_id
    AND status = 'open'
    AND deleted_at IS NULL
  RETURNING id INTO v_deleted_id;

  IF v_deleted_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'errorCode', 'delete_compare_and_set_failed'
    );
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'deletedRequestId', v_deleted_id,
    'softDeleted', false
  );
END;
$$;

ALTER FUNCTION public.delete_open_performance_request_atomic(
  uuid, uuid, text
) OWNER TO postgres;

REVOKE ALL ON FUNCTION public.delete_open_performance_request_atomic(
  uuid, uuid, text
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.delete_open_performance_request_atomic(
  uuid, uuid, text
) TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
