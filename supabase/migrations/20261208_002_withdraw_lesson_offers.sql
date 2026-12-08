
BEGIN;

-- Migration-level lock.
SELECT pg_advisory_xact_lock(2147483000, 20261208);

DO $preflight$
BEGIN
  IF to_regclass('public.lesson_offers') IS NULL
     OR to_regclass('public.lesson_applications') IS NULL
     OR to_regclass('public.performers') IS NULL
     OR to_regclass('public.users') IS NULL
     OR to_regclass('public.line_notification_outbox') IS NULL THEN
    RAISE EXCEPTION 'Required lesson or notification tables are missing';
  END IF;
END;
$preflight$;

-- Distinguish owner-withdrawn offers from capacity-closed offers.
ALTER TABLE public.lesson_offers
  DROP CONSTRAINT IF EXISTS lesson_offers_status_check;

ALTER TABLE public.lesson_offers
  ADD CONSTRAINT lesson_offers_status_check
  CHECK (
    status = ANY (
      ARRAY['open'::text, 'closed'::text, 'withdrawn'::text]
    )
  );

CREATE OR REPLACE FUNCTION public.withdraw_lesson_offer(
  p_lesson_offer_id uuid,
  p_performer_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_offer public.lesson_offers%ROWTYPE;
  v_pending_count integer := 0;
  v_notification_count integer := 0;
BEGIN
  -- Must be acquired before any row lock.
  -- Matches apply_to_lesson_offer and update_lesson_offer_with_levels.
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_lesson_offer_id IS NULL OR p_performer_id IS NULL THEN
    RAISE EXCEPTION 'Invalid lesson offer or performer';
  END IF;

  -- Serialize against applications and edits.
  SELECT *
    INTO v_offer
  FROM public.lesson_offers
  WHERE id = p_lesson_offer_id
    AND performer_id = p_performer_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Lesson offer not found or not owned by performer';
  END IF;

  IF v_offer.status = 'withdrawn' THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_withdrawn', true,
      'rejected_count', 0,
      'notifications_queued', 0
    );
  END IF;

  IF v_offer.status <> 'open' THEN
    RAISE EXCEPTION 'Only open lesson offers can be withdrawn';
  END IF;

  -- Queue notices for active users with pending applications.
  -- The existing BEFORE INSERT trigger resolves recipient_user_id
  -- and binds the event key to that account.
  WITH pending_applicants AS (
    SELECT
      la.id AS application_id,
      u.line_user_id
    FROM public.lesson_applications la
    JOIN public.performers p
      ON p.id = la.applicant_performer_id
    JOIN public.users u
      ON u.id = p.user_id
    WHERE la.lesson_offer_id = p_lesson_offer_id
      AND la.status = 'pending'
      AND u.account_status = 'active'
      AND NULLIF(u.line_user_id, '') IS NOT NULL
      AND u.line_user_id NOT LIKE 'withdrawn:%'
  ),
  queued AS (
    INSERT INTO public.line_notification_outbox (
      event_key,
      recipient_line_user_id,
      messages
    )
    SELECT
      'lesson_offer_withdrawn:' ||
        p_lesson_offer_id::text || ':' ||
        application_id::text,
      line_user_id,
      jsonb_build_array(
        jsonb_build_object(
          'type', 'text',
          'text',
          '応募したレッスン募集が取り下げられました。募集：' ||
          COALESCE(v_offer.title, 'レッスン募集') ||
          E'\nLINEミニアプリから募集状況をご確認ください。'
        )
      )
    FROM pending_applicants
    ON CONFLICT (event_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*)::integer
    INTO v_notification_count
  FROM queued;

  -- Reject pending applications only.
  -- Matched applications and their fees are not modified or refunded.
  UPDATE public.lesson_applications
  SET status = 'rejected'
  WHERE lesson_offer_id = p_lesson_offer_id
    AND status = 'pending';

  GET DIAGNOSTICS v_pending_count = ROW_COUNT;

  -- Mark the owner's offer as withdrawn.
  UPDATE public.lesson_offers
  SET status = 'withdrawn'
  WHERE id = p_lesson_offer_id
    AND performer_id = p_performer_id
    AND status = 'open';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Lesson offer state changed during withdrawal';
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'already_withdrawn', false,
    'rejected_count', v_pending_count,
    'notifications_queued', v_notification_count
  );
END;
$function$;

ALTER FUNCTION public.withdraw_lesson_offer(uuid, uuid)
  OWNER TO postgres;

REVOKE ALL ON FUNCTION public.withdraw_lesson_offer(uuid, uuid)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.withdraw_lesson_offer(uuid, uuid)
  TO service_role;

COMMIT;
