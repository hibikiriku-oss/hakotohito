-- Admin-only, same-account primary-role switch: performer -> facility.
-- Keeps users.id, LINE identity, coin balance, performer profile and all history.
-- Refuses to switch while performer-side work is still actionable.

BEGIN;

SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regprocedure('public.acquire_global_mutation_gate_trigger()') IS NULL THEN
    RAISE EXCEPTION 'Global mutation gate helper is missing';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM (VALUES
      ('users','id'),('users','line_user_id'),('users','user_type'),('users','account_status'),
      ('performers','id'),('performers','user_id'),
      ('facilities','id'),('facilities','user_id'),
      ('matches','request_id'),('matches','performer_id'),('matches','participant_performer_ids'),
      ('matches','band_id'),('matches','status'),('matches','performance_status'),('matches','completed_at'),
      ('performance_requests','id'),('performance_requests','facility_id'),
      ('lesson_offers','id'),('lesson_offers','performer_id'),('lesson_offers','status'),('lesson_offers','lesson_date'),
      ('lesson_applications','lesson_offer_id'),('lesson_applications','applicant_performer_id'),('lesson_applications','status'),
      ('applications','performer_id'),('applications','status'),
      ('band_invitations','invitee_performer_id'),('band_invitations','inviter_performer_id'),('band_invitations','status'),
      ('band_members','performer_id'),('band_members','status')
    ) AS required(table_name,column_name)
    LEFT JOIN information_schema.columns c
      ON c.table_schema='public' AND c.table_name=required.table_name
     AND c.column_name=required.column_name
    WHERE c.column_name IS NULL
  ) THEN
    RAISE EXCEPTION 'Required role-switch schema columns are missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.users'::regclass
      AND tgname='trg_global_mutation_gate'
      AND NOT tgisinternal AND tgenabled <> 'D'
      AND tgfoid=to_regprocedure('public.acquire_global_mutation_gate_trigger()')
  ) THEN
    RAISE EXCEPTION 'Global mutation gate is not installed on users';
  END IF;

  IF to_regprocedure('public.admin_switch_own_account_to_facility(text)') IS NOT NULL THEN
    RAISE EXCEPTION 'Role-switch RPC already exists; inspect before applying';
  END IF;
END;
$preflight$;

CREATE FUNCTION public.admin_switch_own_account_to_facility(p_line_user_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_user public.users%ROWTYPE;
  v_performer_id uuid;
  v_blockers text[] := ARRAY[]::text[];
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', '管理者のLINE認証情報を確認できません');
  END IF;

  SELECT * INTO v_user
  FROM public.users
  WHERE line_user_id = p_line_user_id
  FOR UPDATE;

  IF NOT FOUND OR v_user.account_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', '有効な管理者アカウントが見つかりません');
  END IF;

  IF v_user.user_type = 'facility' THEN
    RETURN jsonb_build_object('success', true, 'alreadyFacility', true, 'message', 'すでに施設アカウントです');
  END IF;

  IF v_user.user_type IS DISTINCT FROM 'performer' THEN
    RETURN jsonb_build_object('success', false, 'error', '演奏者アカウントからのみ切り替えできます');
  END IF;

  SELECT id INTO v_performer_id
  FROM public.performers
  WHERE user_id = v_user.id
  FOR UPDATE;

  IF v_performer_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', '演奏者プロフィールが見つかりません。データを変更せず中止しました');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.matches m
    WHERE m.status = 'active'
      AND m.performance_status NOT IN ('completed', 'cancelled')
      AND m.completed_at IS NULL
      AND (
        m.performer_id = v_performer_id
        OR COALESCE(m.participant_performer_ids, ARRAY[]::uuid[]) @> ARRAY[v_performer_id]::uuid[]
      )
  ) THEN
    v_blockers := array_append(v_blockers, '進行中の演奏・ライブ等のマッチング');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.applications a
    WHERE a.performer_id = v_performer_id AND a.status = 'pending'
  ) THEN
    v_blockers := array_append(v_blockers, '未処理の演奏・イベント等の応募／直接依頼');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.band_invitations bi
    WHERE bi.status = 'pending'
      AND (bi.invitee_performer_id = v_performer_id OR bi.inviter_performer_id = v_performer_id)
  ) THEN
    v_blockers := array_append(v_blockers, '未回答のバンド招待');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.lesson_applications la
    JOIN public.lesson_offers lo ON lo.id = la.lesson_offer_id
    JOIN public.performers teacher ON teacher.id = lo.performer_id
    WHERE (
        la.status = 'pending'
        OR (la.status = 'matched' AND lo.lesson_date >= CURRENT_DATE)
      )
      AND (la.applicant_performer_id = v_performer_id OR teacher.id = v_performer_id)
  ) THEN
    v_blockers := array_append(v_blockers, '未処理または成立済みのレッスン申請');
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.lesson_offers lo
    WHERE lo.performer_id = v_performer_id
      AND lo.status = 'open'
      AND lo.lesson_date >= CURRENT_DATE
  ) THEN
    v_blockers := array_append(v_blockers, '公開中のレッスン募集');
  END IF;

  -- Historical/current band membership alone is not a blocker. Active matches
  -- are already detected from matches.performer_id / participant_performer_ids.

  IF cardinality(v_blockers) > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'blocked', true,
      'blockers', to_jsonb(v_blockers),
      'error', '演奏者側に継続中の情報があります。該当項目を整理してから再度切り替えてください。データは変更していません'
    );
  END IF;

  UPDATE public.users
  SET user_type = 'facility'
  WHERE id = v_user.id
    AND user_type = 'performer'
    AND account_status = 'active';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Primary role update lost its expected row';
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'alreadyFacility', false,
    'message', '施設アカウントへ切り替えました。演奏者プロフィールと履歴は保持されています',
    'nextPath', '/facility'
  );
END;
$function$;

ALTER FUNCTION public.admin_switch_own_account_to_facility(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_switch_own_account_to_facility(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_switch_own_account_to_facility(text) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
