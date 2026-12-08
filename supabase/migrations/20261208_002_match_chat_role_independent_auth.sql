-- Preserve actual participant authorization for both sides of a match,
-- independent of users.user_type. This is required when an existing performer
-- account is switched to facility without deleting its performer profile/history.
BEGIN;

SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regprocedure('public.get_match_chat_page_atomic(uuid,uuid,boolean,timestamptz,uuid,integer,text)') IS NULL THEN
    RAISE EXCEPTION 'get_match_chat_page_atomic is missing; inspect production before applying';
  END IF;
  IF to_regprocedure('public.send_match_chat_message_atomic(uuid,uuid,text,text)') IS NULL THEN
    RAISE EXCEPTION 'send_match_chat_message_atomic is missing; inspect production before applying';
  END IF;
END;
$preflight$;

CREATE OR REPLACE FUNCTION public.get_match_chat_page_atomic(p_match_id uuid, p_user_id uuid, p_summary boolean, p_before_created_at timestamp with time zone, p_before_id uuid, p_page_size integer, p_line_user_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_user public.users%ROWTYPE;
  v_match public.matches%ROWTYPE;
  v_conversation_id uuid;
  v_authorized boolean := false;
  v_unread_count bigint := 0;
  v_messages jsonb := '[]'::jsonb;
  v_has_more boolean := false;
BEGIN
  -- Exclusive gate is intentional: this function creates conversations and marks messages read.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_match_id IS NULL OR p_user_id IS NULL
     OR p_page_size IS NULL OR p_page_size < 1 OR p_page_size > 100
     OR NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL
     OR ((p_before_created_at IS NULL) <> (p_before_id IS NULL))
     OR (COALESCE(p_summary, false) AND p_before_created_at IS NOT NULL) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invalid_input');
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id=p_user_id;
  IF NOT FOUND OR v_user.account_status <> 'active'
     OR v_user.line_user_id IS DISTINCT FROM p_line_user_id
     OR v_user.user_type NOT IN ('performer', 'facility') THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'user_inactive');
  END IF;

  SELECT * INTO v_match FROM public.matches WHERE id=p_match_id;
  IF NOT FOUND OR v_match.status <> 'active'
     OR v_match.performance_status = 'cancelled' THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'match_unavailable');
  END IF;

  -- Authorization is based on actual participation, not the account's current primary role.
  -- This preserves performer-side history after an administrator changes the same account to facility.
  SELECT EXISTS (
    SELECT 1 FROM public.performance_requests pr
    JOIN public.facilities f ON f.id=pr.facility_id
    WHERE pr.id=v_match.request_id AND f.user_id=p_user_id
  ) INTO v_authorized;

  IF NOT v_authorized THEN
    IF v_match.band_id IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1 FROM public.band_members bm
        JOIN public.performers p ON p.id=bm.performer_id
        WHERE bm.band_id=v_match.band_id AND bm.status='active'
          AND bm.role='leader' AND p.user_id=p_user_id
      ) INTO v_authorized;
    ELSE
      SELECT EXISTS (
        SELECT 1 FROM public.performers p
        WHERE p.id=v_match.performer_id AND p.user_id=p_user_id
      ) INTO v_authorized;
    END IF;
  END IF;

  IF NOT v_authorized THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_authorized');
  END IF;

  INSERT INTO public.conversations (match_id)
  VALUES (p_match_id)
  ON CONFLICT (match_id) DO NOTHING;
  SELECT id INTO v_conversation_id
  FROM public.conversations WHERE match_id=p_match_id;
  IF v_conversation_id IS NULL THEN
    RAISE EXCEPTION 'Conversation could not be created';
  END IF;

  IF COALESCE(p_summary, false) THEN
    SELECT COUNT(*) INTO v_unread_count
    FROM public.messages
    WHERE conversation_id=v_conversation_id
      AND sender_id <> p_user_id AND read_at IS NULL;
    RETURN jsonb_build_object('success', true, 'unreadCount', v_unread_count);
  END IF;

  IF p_before_created_at IS NULL THEN
    UPDATE public.messages
    SET read_at=now()
    WHERE conversation_id=v_conversation_id
      AND sender_id <> p_user_id AND read_at IS NULL;
  END IF;

  WITH page AS (
    SELECT m.id, m.sender_id, m.message, m.read_at, m.created_at,
           u.id AS joined_user_id, u.display_name, u.picture_url,
           row_number() OVER (ORDER BY m.created_at DESC, m.id DESC) AS rn
    FROM public.messages m
    LEFT JOIN public.users u ON u.id=m.sender_id
    WHERE m.conversation_id=v_conversation_id
      AND (p_before_created_at IS NULL
        OR (m.created_at, m.id) < (p_before_created_at, p_before_id))
    ORDER BY m.created_at DESC, m.id DESC
    LIMIT p_page_size + 1
  )
  SELECT
    COALESCE(jsonb_agg(jsonb_build_object(
      'id', page.id,
      'message', page.message,
      'read_at', page.read_at,
      'created_at', page.created_at,
      'isMine', page.sender_id=p_user_id,
      'users', CASE WHEN page.joined_user_id IS NULL THEN NULL
        ELSE jsonb_build_object('display_name', page.display_name, 'picture_url', page.picture_url) END
    ) ORDER BY page.created_at ASC, page.id ASC) FILTER (WHERE page.rn <= p_page_size), '[]'::jsonb),
    COALESCE(bool_or(page.rn > p_page_size), false)
  INTO v_messages, v_has_more
  FROM page;

  RETURN jsonb_build_object('success', true, 'messages', v_messages, 'hasMore', v_has_more);
END;
$function$;

CREATE OR REPLACE FUNCTION public.send_match_chat_message_atomic(p_match_id uuid, p_user_id uuid, p_message text, p_line_user_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_match public.matches%ROWTYPE;
  v_user public.users%ROWTYPE;
  v_conversation_id uuid;
  v_message_row public.messages%ROWTYPE;
  v_display_name text;
  v_picture_url text;
  v_is_authorized boolean := false;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);
  IF p_match_id IS NULL OR p_user_id IS NULL
     OR NULLIF(btrim(COALESCE(p_message, '')), '') IS NULL
     OR NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL
     OR char_length(p_message) > 1000 THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invalid_input');
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id=p_user_id;
  IF NOT FOUND OR v_user.account_status <> 'active'
     OR v_user.line_user_id IS DISTINCT FROM p_line_user_id
     OR v_user.user_type NOT IN ('performer', 'facility') THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'user_inactive');
  END IF;

  SELECT * INTO v_match FROM public.matches WHERE id=p_match_id;
  IF NOT FOUND OR v_match.status <> 'active'
     OR v_match.performance_status = 'cancelled' THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'match_unavailable');
  END IF;

  -- Authorization is based on actual participation, not the account's current primary role.
  -- This preserves performer-side history after an administrator changes the same account to facility.
  SELECT EXISTS (
    SELECT 1 FROM public.performance_requests pr
    JOIN public.facilities f ON f.id=pr.facility_id
    WHERE pr.id=v_match.request_id AND f.user_id=p_user_id
  ) INTO v_is_authorized;

  IF NOT v_is_authorized THEN
    IF v_match.band_id IS NOT NULL THEN
      SELECT EXISTS (
        SELECT 1 FROM public.band_members bm
        JOIN public.performers p ON p.id=bm.performer_id
        WHERE bm.band_id=v_match.band_id AND bm.status='active'
          AND bm.role='leader' AND p.user_id=p_user_id
      ) INTO v_is_authorized;
    ELSE
      SELECT EXISTS (
        SELECT 1 FROM public.performers p
        WHERE p.id=v_match.performer_id AND p.user_id=p_user_id
      ) INTO v_is_authorized;
    END IF;
  END IF;

  IF NOT v_is_authorized THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_authorized');
  END IF;

  INSERT INTO public.conversations (match_id)
  VALUES (p_match_id)
  ON CONFLICT (match_id) DO NOTHING;
  SELECT id INTO v_conversation_id
  FROM public.conversations WHERE match_id=p_match_id;
  IF v_conversation_id IS NULL THEN
    RAISE EXCEPTION 'Conversation could not be created';
  END IF;

  INSERT INTO public.messages (conversation_id, sender_id, message)
  VALUES (v_conversation_id, p_user_id, btrim(p_message))
  RETURNING * INTO v_message_row;

  SELECT display_name, picture_url INTO v_display_name, v_picture_url
  FROM public.users WHERE id=p_user_id;

  RETURN jsonb_build_object('success', true, 'message', jsonb_build_object(
    'id', v_message_row.id, 'message', v_message_row.message,
    'read_at', v_message_row.read_at, 'created_at', v_message_row.created_at,
    'users', jsonb_build_object('display_name', v_display_name, 'picture_url', v_picture_url)
  ));
END;
$function$;

ALTER FUNCTION public.get_match_chat_page_atomic(uuid,uuid,boolean,timestamptz,uuid,integer,text) OWNER TO postgres;
ALTER FUNCTION public.send_match_chat_message_atomic(uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.get_match_chat_page_atomic(uuid,uuid,boolean,timestamptz,uuid,integer,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.send_match_chat_message_atomic(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_match_chat_page_atomic(uuid,uuid,boolean,timestamptz,uuid,integer,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.send_match_chat_message_atomic(uuid,uuid,text,text) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
