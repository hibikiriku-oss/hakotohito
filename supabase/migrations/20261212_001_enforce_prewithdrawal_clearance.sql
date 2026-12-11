-- MMatch: require users to settle every active obligation before withdrawal.
-- Based on the 2026-12-11 source ZIP and the already-agreed withdrawal policy.
-- No cancellation, rejection, refund, request closure, lesson cleanup, or invite
-- cleanup is performed by withdrawal. The existing band handover/disband lifecycle
-- remains unchanged after all trade/application obligations have been cleared.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regprocedure('public.withdraw_user_account(text)') IS NULL
     OR to_regprocedure('public.withdraw_user_account_with_notification_outbox(text)') IS NULL
     OR to_regprocedure('public.cancel_match_with_direct_invite_refund(uuid,uuid)') IS NULL
     OR to_regprocedure('public.refund_coin_transaction(uuid,text)') IS NULL
     OR to_regprocedure('public.reject_direct_invitation_with_refund(uuid,uuid)') IS NULL
     OR to_regprocedure('public.acquire_global_mutation_gate_trigger()') IS NULL
     OR to_regclass('public.users') IS NULL
     OR to_regclass('public.performers') IS NULL
     OR to_regclass('public.facilities') IS NULL
     OR to_regclass('public.matches') IS NULL
     OR to_regclass('public.performance_requests') IS NULL
     OR to_regclass('public.applications') IS NULL
     OR to_regclass('public.application_attempts') IS NULL
     OR to_regclass('public.lesson_offers') IS NULL
     OR to_regclass('public.lesson_applications') IS NULL
     OR to_regclass('public.band_invitations') IS NULL
     OR to_regclass('public.band_members') IS NULL
     OR to_regclass('public.bands') IS NULL
     OR to_regclass('public.line_registration_history') IS NULL
     OR to_regclass('public.line_notification_outbox') IS NULL THEN
    RAISE EXCEPTION 'Withdrawal preflight: a required current production object is missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
    WHERE p.oid=to_regprocedure('public.withdraw_user_account(text)')
      AND p.prosecdef = true
      AND p.proowner = 'postgres'::regrole
  ) THEN
    RAISE EXCEPTION 'Withdrawal preflight: withdraw_user_account must remain postgres-owned SECURITY DEFINER';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM (VALUES
      ('users','id'),('users','line_user_id'),('users','user_type'),('users','account_status'),('users','withdrawn_at'),('users','display_name'),('users','picture_url'),('users','avatar_type'),('users','avatar_emoji'),
      ('performers','id'),('performers','user_id'),('performers','name'),('performers','instruments'),('performers','genres'),('performers','area'),('performers','areas'),('performers','bio'),('performers','status_level'),
      ('facilities','id'),('facilities','user_id'),('facilities','name'),('facilities','address'),('facilities','description'),('facilities','facility_type'),
      ('matches','id'),('matches','request_id'),('matches','performer_id'),('matches','participant_performer_ids'),('matches','band_id'),('matches','status'),('matches','performance_status'),('matches','completed_at'),('matches','completion_disputed_at'),('matches','matched_at'),
      ('performance_requests','id'),('performance_requests','facility_id'),('performance_requests','status'),
      ('applications','id'),('applications','request_id'),('applications','performer_id'),('applications','band_id'),('applications','source'),('applications','status'),
      ('application_attempts','application_id'),('application_attempts','performer_id'),('application_attempts','band_id'),('application_attempts','status'),('application_attempts','updated_at'),
      ('lesson_offers','id'),('lesson_offers','performer_id'),('lesson_offers','status'),
      ('lesson_applications','id'),('lesson_applications','lesson_offer_id'),('lesson_applications','applicant_performer_id'),('lesson_applications','status'),
      ('band_invitations','id'),('band_invitations','inviter_performer_id'),('band_invitations','invitee_performer_id'),('band_invitations','band_id'),('band_invitations','status'),('band_members','band_id'),('band_members','performer_id'),('band_members','role'),('band_members','status'),
      ('line_registration_history','line_user_id_hash'),('line_registration_history','last_withdrawn_at'),('line_registration_history','updated_at'),
      ('line_notification_outbox','event_key'),('line_notification_outbox','recipient_line_user_id'),('line_notification_outbox','messages')
    ) AS required(table_name,column_name)
    LEFT JOIN information_schema.columns c
      ON c.table_schema='public' AND c.table_name=required.table_name
     AND c.column_name=required.column_name
    WHERE c.column_name IS NULL
  ) THEN
    RAISE EXCEPTION 'Withdrawal preflight: required columns differ from the 2026-12-11 source contract';
  END IF;
  IF EXISTS (
    SELECT 1
    FROM unnest(ARRAY[
      'users','performers','facilities','matches','performance_requests','applications','application_attempts',
      'lesson_offers','lesson_applications','band_invitations','band_members','bands','line_registration_history','line_notification_outbox'
    ]) AS required(table_name)
    WHERE NOT EXISTS (
      SELECT 1 FROM pg_trigger t
      WHERE t.tgrelid=to_regclass('public.' || required.table_name)
        AND t.tgname='trg_global_mutation_gate'
        AND NOT t.tgisinternal AND t.tgenabled <> 'D'
        AND t.tgfoid=to_regprocedure('public.acquire_global_mutation_gate_trigger()')
    )
  ) THEN
    RAISE EXCEPTION 'Withdrawal preflight: required global mutation gate trigger is missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
    WHERE t.tgrelid='public.users'::regclass
      AND t.tgname='trg_close_pending_lesson_applications_on_withdrawal'
      AND NOT t.tgisinternal AND t.tgenabled <> 'D'
      AND t.tgfoid=to_regprocedure('public.close_pending_lesson_applications_on_withdrawal()')
  ) THEN
    RAISE EXCEPTION 'Withdrawal preflight: pending lesson close trigger is missing';
  END IF;
  IF (to_regclass('public.live_events') IS NULL) <> (to_regclass('public.live_event_participants') IS NULL) THEN
    RAISE EXCEPTION 'Withdrawal preflight: only one live event relation exists';
  END IF;
  IF to_regclass('public.live_events') IS NOT NULL
     AND to_regclass('public.live_event_participants') IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_events' AND column_name='host_performer_id')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_events' AND column_name='status')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_events' AND column_name='event_date')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_event_participants' AND column_name='performer_id')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_event_participants' AND column_name='status')
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='live_event_participants' AND column_name IN ('live_event_id','event_id')) THEN
      RAISE EXCEPTION 'Withdrawal preflight: live event schema is not recognized';
    END IF;
  END IF;
END;
$preflight$;

CREATE OR REPLACE FUNCTION public.assert_account_withdrawal_ready(p_line_user_id text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id uuid;
  v_user_type text;
  v_performer_id uuid;
  v_facility_id uuid;
  v_blockers text[] := ARRAY[]::text[];
  v_live_event_blocked boolean := false;
  v_event_fk_column text;
BEGIN
  -- Serialize the preflight with every mutation protected by the shared gate.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_line_user_id IS NULL OR btrim(p_line_user_id) = '' THEN
    RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: LINEユーザーIDを確認できません。再ログインしてください。';
  END IF;

  SELECT u.id, u.user_type
    INTO v_user_id, v_user_type
  FROM public.users u
  WHERE u.line_user_id = p_line_user_id
    AND u.account_status = 'active'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: 有効なアカウントが見つからないか、すでに退会しています。';
  END IF;

  SELECT p.id INTO v_performer_id
  FROM public.performers p WHERE p.user_id = v_user_id FOR UPDATE;
  SELECT f.id INTO v_facility_id
  FROM public.facilities f WHERE f.user_id = v_user_id FOR UPDATE;

  IF v_performer_id IS NULL AND v_facility_id IS NULL THEN
    RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: プロフィール情報を確認できないため退会できません。運営にお問い合わせください。';
  END IF;
  IF (v_user_type = 'performer' AND v_performer_id IS NULL)
     OR (v_user_type = 'facility' AND v_facility_id IS NULL) THEN
    RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: アカウント種別とプロフィール情報が一致しません。運営にお問い合わせください。';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.matches m
    JOIN public.performance_requests pr ON pr.id = m.request_id
    WHERE m.status = 'active'
      AND m.performance_status NOT IN ('completed','cancelled')
      AND m.completed_at IS NULL
      AND (
        (v_facility_id IS NOT NULL AND pr.facility_id = v_facility_id)
        OR
        (v_performer_id IS NOT NULL AND (
          m.performer_id = v_performer_id
          OR COALESCE(m.participant_performer_ids, ARRAY[]::uuid[]) @> ARRAY[v_performer_id]::uuid[]
        ))
      )
  ) THEN
    v_blockers := array_append(v_blockers, '進行中・成立済みのマッチングを通常のキャンセル機能で終了');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.applications a
    JOIN public.performance_requests pr ON pr.id = a.request_id
    WHERE a.status = 'pending'
      AND (
        (v_facility_id IS NOT NULL AND pr.facility_id = v_facility_id)
        OR
        (v_performer_id IS NOT NULL AND (
          a.performer_id = v_performer_id
          OR a.band_id IN (
            SELECT bm.band_id FROM public.band_members bm
            WHERE bm.performer_id = v_performer_id AND bm.status = 'active'
          )
        ))
      )
  ) OR EXISTS (
    SELECT 1
    FROM public.application_attempts aa
    LEFT JOIN public.applications a ON a.id = aa.application_id
    LEFT JOIN public.performance_requests pr ON pr.id = a.request_id
    WHERE aa.status = 'pending'
      AND (
        (v_facility_id IS NOT NULL AND pr.facility_id = v_facility_id)
        OR
        (v_performer_id IS NOT NULL AND (
          aa.performer_id = v_performer_id
          OR aa.band_id IN (
            SELECT bm.band_id FROM public.band_members bm
            WHERE bm.performer_id = v_performer_id AND bm.status = 'active'
          )
        ))
      )
  ) THEN
    v_blockers := array_append(v_blockers, '演奏応募・バンド応募を通常の応募取り下げ機能で終了');
  END IF;

  IF v_facility_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.performance_requests pr
    WHERE pr.facility_id = v_facility_id AND pr.status IN ('open','matched')
  ) THEN
    v_blockers := array_append(v_blockers, '募集中・進行中の案件を通常の募集終了／キャンセル機能で終了');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.applications a
    JOIN public.performance_requests pr ON pr.id = a.request_id
    WHERE a.source = 'facility_invite' AND a.status = 'pending'
      AND (
        (v_facility_id IS NOT NULL AND pr.facility_id = v_facility_id)
        OR (v_performer_id IS NOT NULL AND a.performer_id = v_performer_id)
      )
  ) THEN
    v_blockers := array_append(v_blockers, '未成立の直接依頼を送信側は取り下げ、受信側は辞退');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.lesson_applications la
    JOIN public.lesson_offers lo ON lo.id = la.lesson_offer_id
    JOIN public.performers teacher ON teacher.id = lo.performer_id
    JOIN public.performers applicant ON applicant.id = la.applicant_performer_id
    WHERE la.status = 'matched'
      AND (teacher.user_id = v_user_id OR applicant.user_id = v_user_id)
  ) THEN
    v_blockers := array_append(v_blockers, '成立済みレッスンの対応を完了');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.lesson_applications la
    JOIN public.lesson_offers lo ON lo.id = la.lesson_offer_id
    JOIN public.performers teacher ON teacher.id = lo.performer_id
    JOIN public.performers applicant ON applicant.id = la.applicant_performer_id
    WHERE la.status = 'pending'
      AND (teacher.user_id = v_user_id OR applicant.user_id = v_user_id)
  ) THEN
    v_blockers := array_append(v_blockers, '未処理のレッスン応募を通常機能で辞退・取り下げ');
  END IF;

  IF v_performer_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.lesson_offers lo
    WHERE lo.performer_id = v_performer_id AND lo.status = 'open'
  ) THEN
    v_blockers := array_append(v_blockers, '公開中のレッスン募集を通常機能で取り下げ');
  END IF;

  IF v_performer_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.band_invitations bi
    WHERE bi.status = 'pending'
      AND (
        bi.inviter_performer_id = v_performer_id
        OR bi.invitee_performer_id = v_performer_id
        OR bi.band_id IN (
          SELECT bm.band_id FROM public.band_members bm
          WHERE bm.performer_id = v_performer_id
            AND bm.status = 'active' AND bm.role = 'leader'
        )
      )
  ) THEN
    v_blockers := array_append(v_blockers, '未回答のバンド招待を承認または辞退');
  END IF;

  -- A hosted or confirmed live event must be ended/left through its own feature.
  IF v_performer_id IS NOT NULL
     AND to_regclass('public.live_events') IS NOT NULL
     AND to_regclass('public.live_event_participants') IS NOT NULL THEN
    SELECT CASE
      WHEN EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema='public' AND table_name='live_event_participants'
          AND column_name='live_event_id'
      ) THEN 'live_event_id'
      WHEN EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema='public' AND table_name='live_event_participants'
          AND column_name='event_id'
      ) THEN 'event_id'
      ELSE NULL
    END INTO v_event_fk_column;
    IF v_event_fk_column IS NULL THEN
      RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: ライブ募集の関連情報を確認できないため退会できません。運営にお問い合わせください。';
    END IF;
    EXECUTE format($sql$
      SELECT
        EXISTS (
          SELECT 1 FROM public.live_events e
          WHERE e.host_performer_id = $1
            AND e.status <> 'cancelled'
            AND e.event_date >= CURRENT_DATE
        )
        OR EXISTS (
          SELECT 1
          FROM public.live_event_participants ep
          JOIN public.live_events e ON e.id = ep.%I
          WHERE ep.performer_id = $1
            AND ep.status = 'confirmed'
            AND e.status <> 'cancelled'
            AND e.event_date >= CURRENT_DATE
        )
    $sql$, v_event_fk_column) INTO v_live_event_blocked USING v_performer_id;
    IF v_live_event_blocked THEN
      v_blockers := array_append(v_blockers, '主催中・参加確定中のライブ募集を通常機能で中止または参加取消');
    END IF;
  END IF;

  IF cardinality(v_blockers) > 0 THEN
    RAISE EXCEPTION 'WITHDRAWAL_BLOCKED: 退会前に次の未処理項目を本人が通常機能で終了してください：%。退会処理による自動キャンセル・応募終了・返金は行いません。',
      array_to_string(v_blockers, '；');
  END IF;
END;
$function$;

ALTER FUNCTION public.assert_account_withdrawal_ready(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.assert_account_withdrawal_ready(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assert_account_withdrawal_ready(text) TO service_role;

-- Keep the existing integrated lifecycle implementation, but make it callable
-- only from the SECURITY DEFINER wrapper after the new preflight succeeds.
REVOKE ALL ON FUNCTION public.withdraw_user_account(text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.withdraw_user_account_with_notification_outbox(
  p_line_user_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
  v_item jsonb;
  v_line_user_id text;
  v_band_id text;
  v_recipient_user_id text;
  v_text text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  PERFORM public.assert_account_withdrawal_ready(p_line_user_id);

  v_result := public.withdraw_user_account(p_line_user_id);
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  -- The only remaining withdrawal-side notice is the already-established
  -- leader departure/disband notice. No match, application, invitation,
  -- lesson, request, or refund is changed by the withdrawal transaction.
  FOR v_item IN
    SELECT value
    FROM jsonb_array_elements(COALESCE(v_result->'pendingBandDisbandNotifications', '[]'::jsonb))
  LOOP
    v_line_user_id := v_item->>'lineUserId';
    v_band_id := v_item->>'bandId';
    v_recipient_user_id := v_item->>'recipientUserId';
    IF NULLIF(v_line_user_id, '') IS NULL
       OR v_line_user_id LIKE 'withdrawn:%'
       OR v_line_user_id IS NOT DISTINCT FROM p_line_user_id
       OR NULLIF(v_band_id, '') IS NULL
       OR NULLIF(v_recipient_user_id, '') IS NULL THEN
      CONTINUE;
    END IF;
    v_text := 'リーダーの退会に伴い、バンド「' || COALESCE(v_item->>'bandName','バンド') || '」は解散しました。';
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES (
      'withdrawal_band_disband:' || v_band_id || ':' || v_recipient_user_id,
      v_line_user_id,
      jsonb_build_array(jsonb_build_object('type','text','text',v_text))
    ) ON CONFLICT (event_key) DO NOTHING;
  END LOOP;

  RETURN v_result;
END;
$function$;

ALTER FUNCTION public.withdraw_user_account_with_notification_outbox(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.withdraw_user_account_with_notification_outbox(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.withdraw_user_account_with_notification_outbox(text) TO service_role;

-- Restore the normal user-initiated match-cancellation Outbox RPC. It is absent
-- in the supplied Production snapshot but both cancellation APIs already call it.
CREATE OR REPLACE FUNCTION public.cancel_match_with_notification_outbox(
  p_match_id uuid,
  p_facility_id uuid,
  p_actor_user_id uuid,
  p_actor_role text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_match public.matches%ROWTYPE;
  v_request public.performance_requests%ROWTYPE;
  v_result jsonb;
  v_is_facility_actor boolean := false;
  v_is_performer_actor boolean := false;
  v_text text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_actor_user_id IS NULL OR p_actor_role IS NULL
     OR p_actor_role NOT IN ('facility', 'performer') THEN
    RAISE EXCEPTION 'A valid actor user ID and role are required';
  END IF;

  SELECT * INTO v_match FROM public.matches WHERE id = p_match_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', 'マッチングが見つかりません');
  END IF;
  SELECT * INTO v_request FROM public.performance_requests WHERE id = v_match.request_id;
  IF NOT FOUND OR v_request.facility_id IS DISTINCT FROM p_facility_id THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', 'この案件をキャンセルする権限がありません');
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.facilities f
    WHERE f.id = p_facility_id AND f.user_id = p_actor_user_id
  ) INTO v_is_facility_actor;
  SELECT EXISTS (
    SELECT 1 FROM public.performers p
    WHERE p.user_id = p_actor_user_id
      AND (
        (v_match.band_id IS NULL AND p.id = v_match.performer_id)
        OR (v_match.band_id IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.band_members bm
          WHERE bm.band_id = v_match.band_id AND bm.performer_id = p.id
            AND bm.status = 'active' AND bm.role = 'leader'
        ))
      )
  ) INTO v_is_performer_actor;

  IF p_actor_role = 'facility' AND NOT v_is_facility_actor THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', 'この施設のキャンセル権限がありません');
  ELSIF p_actor_role = 'performer' AND NOT v_is_performer_actor THEN
    RETURN jsonb_build_object('success', false, 'errorMessage', 'この演奏者のキャンセル権限がありません');
  END IF;

  v_result := public.cancel_match_with_direct_invite_refund(p_match_id, p_facility_id);
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;

  v_text := CASE WHEN p_actor_role = 'facility'
    THEN '施設がマッチングをキャンセルしました。案件：'
    ELSE '演奏者がマッチングをキャンセルしました。案件：'
  END || COALESCE(v_request.title, '案件') || E'\nLINEミニアプリから詳細をご確認ください。';

  IF p_actor_role = 'facility' THEN
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    SELECT DISTINCT
      'match_cancelled:' || p_match_id::text || ':' || p_actor_user_id::text || ':' || u.line_user_id,
      u.line_user_id,
      jsonb_build_array(jsonb_build_object('type','text','text',v_text))
    FROM (
      SELECT v_match.performer_id AS performer_id
      UNION
      SELECT unnest(COALESCE(v_match.participant_performer_ids, ARRAY[]::uuid[]))
    ) ids
    JOIN public.performers p ON p.id = ids.performer_id
    JOIN public.users u ON u.id = p.user_id
    WHERE u.account_status = 'active'
      AND NULLIF(u.line_user_id, '') IS NOT NULL
      AND u.line_user_id NOT LIKE 'withdrawn:%'
      AND u.id IS DISTINCT FROM p_actor_user_id
    ON CONFLICT (event_key) DO NOTHING;
  ELSE
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    SELECT
      'match_cancelled:' || p_match_id::text || ':' || p_actor_user_id::text || ':' || u.line_user_id,
      u.line_user_id,
      jsonb_build_array(jsonb_build_object('type','text','text',v_text))
    FROM public.facilities f
    JOIN public.users u ON u.id = f.user_id
    WHERE f.id = p_facility_id
      AND u.account_status = 'active'
      AND NULLIF(u.line_user_id, '') IS NOT NULL
      AND u.line_user_id NOT LIKE 'withdrawn:%'
      AND u.id IS DISTINCT FROM p_actor_user_id
    ON CONFLICT (event_key) DO NOTHING;
  END IF;
  RETURN v_result;
END;
$function$;
ALTER FUNCTION public.cancel_match_with_notification_outbox(uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.cancel_match_with_notification_outbox(uuid,uuid,uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_match_with_notification_outbox(uuid,uuid,uuid,text) TO service_role;

-- Restore the normal performer-side direct-invitation rejection/fee refund
-- notification RPC used by the existing application route.
CREATE OR REPLACE FUNCTION public.reject_direct_invitation_with_notification_outbox(
  p_application_id uuid,
  p_performer_id uuid,
  p_actor_user_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_result jsonb;
  v_application public.applications%ROWTYPE;
  v_facility_user_id uuid;
  v_line_user_id text;
  v_title text;
  v_was_refunded boolean := false;
  v_performer_name text;
  v_text text;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_actor_user_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.performers p
    WHERE p.id = p_performer_id AND p.user_id = p_actor_user_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error_message', 'この依頼を辞退する権限がありません');
  END IF;
  SELECT * INTO v_application
  FROM public.applications
  WHERE id = p_application_id AND performer_id = p_performer_id AND source = 'facility_invite';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_message', '依頼が見つかりません');
  END IF;
  SELECT f.user_id, u.line_user_id, pr.title
  INTO v_facility_user_id, v_line_user_id, v_title
  FROM public.performance_requests pr
  JOIN public.facilities f ON f.id = pr.facility_id
  JOIN public.users u ON u.id = f.user_id
  WHERE pr.id = v_application.request_id AND u.account_status = 'active';
  SELECT COALESCE(NULLIF(p.name, ''), NULLIF(u.display_name, ''), '演奏者')
  INTO v_performer_name
  FROM public.performers p JOIN public.users u ON u.id = p.user_id
  WHERE p.id = p_performer_id;

  SELECT to_jsonb(r) INTO v_result
  FROM public.reject_direct_invitation_with_refund(p_application_id, p_performer_id) r;
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN COALESCE(v_result, jsonb_build_object('success', false, 'error_message', '依頼を辞退できませんでした'));
  END IF;
  SELECT EXISTS (
    SELECT 1
    FROM public.coin_transactions source
    JOIN public.coin_transactions refund
      ON refund.source_transaction_id = source.id
      OR refund.idempotency_key = 'refund_source:' || source.id::text
    WHERE source.idempotency_key =
        'direct_invite_fee:' || v_application.request_id::text || ':' || p_performer_id::text
      AND source.application_id = p_application_id
      AND source.transaction_type = 'direct_invite_fee'
      AND source.amount < 0
      AND refund.amount > 0
  ) OR EXISTS (
    SELECT 1 FROM public.coin_transactions legacy_refund
    WHERE legacy_refund.application_id = p_application_id
      AND legacy_refund.transaction_type = 'admin_adjustment'
      AND legacy_refund.amount > 0
      AND legacy_refund.idempotency_key = 'direct_invite_refund:' || p_application_id::text
  ) INTO v_was_refunded;
  v_text := COALESCE(v_performer_name, '演奏者') || 'さんが依頼を辞退しました。案件：' || COALESCE(v_title, '案件') ||
    CASE WHEN v_was_refunded
      THEN E'\n旧方式で徴収されていた直接依頼手数料は返金されました。'
      ELSE E'\n今回の依頼ではマッチング成立前の手数料徴収はありません。'
    END;
  v_result := v_result || jsonb_build_object('was_refunded', v_was_refunded);

  IF v_facility_user_id IS NOT NULL
     AND v_facility_user_id IS DISTINCT FROM p_actor_user_id
     AND NULLIF(v_line_user_id, '') IS NOT NULL
     AND v_line_user_id NOT LIKE 'withdrawn:%' THEN
    INSERT INTO public.line_notification_outbox(event_key, recipient_line_user_id, messages)
    VALUES (
      'direct_invitation_rejected:' || p_application_id::text || ':' || v_line_user_id,
      v_line_user_id,
      jsonb_build_array(jsonb_build_object('type','text','text',v_text))
    ) ON CONFLICT (event_key) DO NOTHING;
  END IF;
  RETURN v_result;
END;
$function$;
ALTER FUNCTION public.reject_direct_invitation_with_notification_outbox(uuid,uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reject_direct_invitation_with_notification_outbox(uuid,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reject_direct_invitation_with_notification_outbox(uuid,uuid,uuid) TO service_role;

COMMIT;
