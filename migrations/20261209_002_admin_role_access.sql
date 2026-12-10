-- Admin-only role availability state. Does not modify users.user_type,
-- account_status, LINE identity, profiles, balances, or the 20261208 role switch.
BEGIN;

SELECT pg_advisory_xact_lock(2147483000, 20261209);

DO $preflight$
BEGIN
  IF to_regclass('public.users') IS NULL
     OR to_regclass('public.performers') IS NULL
     OR to_regclass('public.facilities') IS NULL THEN
    RAISE EXCEPTION 'Required users/performers/facilities tables are missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='users' AND column_name='line_user_id'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='users' AND column_name='user_type'
  ) THEN
    RAISE EXCEPTION 'Required user identity/role columns are missing';
  END IF;
END;
$preflight$;

CREATE TABLE public.admin_role_access (
  user_id uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE RESTRICT,
  performer_enabled boolean NOT NULL DEFAULT false,
  facility_enabled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.admin_role_access_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  role_name text NOT NULL CHECK (role_name IN ('performer','facility')),
  enabled boolean NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.admin_role_selection_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  role_name text CHECK (role_name IN ('performer','facility')),
  action text NOT NULL CHECK (action IN ('role_selected','admin_returned')),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.admin_role_access ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_role_access_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_role_selection_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.admin_role_access FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.admin_role_access_audit FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.admin_role_selection_audit FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.admin_role_access TO service_role;
GRANT SELECT, INSERT ON TABLE public.admin_role_access_audit TO service_role;
GRANT INSERT ON TABLE public.admin_role_selection_audit TO service_role;
GRANT USAGE, SELECT ON SEQUENCE public.admin_role_access_audit_id_seq TO service_role;
GRANT USAGE, SELECT ON SEQUENCE public.admin_role_selection_audit_id_seq TO service_role;

CREATE FUNCTION public.admin_set_own_role_access(
  p_line_user_id text,
  p_role text,
  p_enabled boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_user public.users%ROWTYPE;
  v_performer_exists boolean;
  v_facility_exists boolean;
  v_old_performer boolean;
  v_old_facility boolean;
  v_new_performer boolean;
  v_new_facility boolean;
BEGIN
  IF NULLIF(btrim(COALESCE(p_line_user_id,'')), '') IS NULL
     OR p_role IS NULL
     OR p_role NOT IN ('performer','facility')
     OR p_enabled IS NULL THEN
    RETURN jsonb_build_object('success',false,'error','入力内容を確認してください');
  END IF;

  SELECT * INTO v_user
  FROM public.users
  WHERE line_user_id = p_line_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success',false,'error','管理者アカウントが見つかりません');
  END IF;

  SELECT EXISTS(SELECT 1 FROM public.performers WHERE user_id=v_user.id),
         EXISTS(SELECT 1 FROM public.facilities WHERE user_id=v_user.id)
    INTO v_performer_exists, v_facility_exists;

  INSERT INTO public.admin_role_access(user_id, performer_enabled, facility_enabled)
  VALUES (
    v_user.id,
    v_user.user_type='performer' AND v_performer_exists,
    v_user.user_type='facility' AND v_facility_exists
  )
  ON CONFLICT (user_id) DO NOTHING;

  SELECT performer_enabled, facility_enabled
    INTO v_old_performer, v_old_facility
  FROM public.admin_role_access
  WHERE user_id=v_user.id
  FOR UPDATE;

  v_new_performer := v_old_performer;
  v_new_facility := v_old_facility;

  IF p_role='performer' THEN
    v_new_performer := p_enabled;
  ELSE
    v_new_facility := p_enabled;
  END IF;

  UPDATE public.admin_role_access
  SET performer_enabled=v_new_performer,
      facility_enabled=v_new_facility,
      updated_at=now()
  WHERE user_id=v_user.id;

  INSERT INTO public.admin_role_access_audit(user_id,role_name,enabled)
  VALUES (v_user.id,p_role,p_enabled);

  RETURN jsonb_build_object(
    'success',true,
    'performerEnabled',v_new_performer,
    'facilityEnabled',v_new_facility,
    'performerAvailable',v_performer_exists,
    'facilityAvailable',v_facility_exists
  );
END;
$function$;

ALTER FUNCTION public.admin_set_own_role_access(text,text,boolean) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.admin_set_own_role_access(text,text,boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_own_role_access(text,text,boolean) TO service_role;



-- Dual-role admins must pass the same DB-side performer checks as normal performers.
-- admin_role_access rows are writable only by the service-role admin endpoint/RPC.
CREATE OR REPLACE FUNCTION public.create_band_invitation_atomic(
  p_inviter_performer_id uuid,
  p_band_id uuid,
  p_invitee_performer_id uuid,
  p_message text,
  p_line_user_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_band public.bands%ROWTYPE;
  v_invitation public.band_invitations%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(2147483000, 20261116);

  IF p_inviter_performer_id IS NULL OR p_band_id IS NULL OR p_invitee_performer_id IS NULL
     OR p_inviter_performer_id = p_invitee_performer_id
     OR NULLIF(btrim(COALESCE(p_line_user_id, '')), '') IS NULL
     OR char_length(COALESCE(p_message, '')) > 500 THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invalid_input');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.performers p JOIN public.users u ON u.id=p.user_id
    WHERE p.id=p_inviter_performer_id AND u.account_status='active'
      AND (u.user_type='performer' OR EXISTS (SELECT 1 FROM public.admin_role_access ara WHERE ara.user_id=u.id AND ara.performer_enabled))
      AND u.line_user_id=p_line_user_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'inviter_inactive');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.performers p JOIN public.users u ON u.id=p.user_id
    WHERE p.id=p_invitee_performer_id AND u.account_status='active'
      AND (
        u.user_type='performer'
        OR EXISTS (
          SELECT 1 FROM public.admin_role_access ara
          WHERE ara.user_id=u.id AND ara.performer_enabled
        )
      )
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'invitee_not_found');
  END IF;

  SELECT * INTO v_band FROM public.bands WHERE id=p_band_id FOR UPDATE;
  IF NOT FOUND OR v_band.status <> 'active' THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'band_not_active');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.band_members
    WHERE band_id=p_band_id AND performer_id=p_inviter_performer_id
      AND status='active' AND role='leader'
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'not_active_leader');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.band_members
    WHERE band_id=p_band_id AND performer_id=p_invitee_performer_id AND status='active'
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'already_member');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.band_invitations
    WHERE band_id=p_band_id AND invitee_performer_id=p_invitee_performer_id AND status='pending'
  ) THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'pending_invitation');
  END IF;

  BEGIN
    INSERT INTO public.band_invitations (
      band_id, inviter_performer_id, invitee_performer_id, message, status
    ) VALUES (
      p_band_id, p_inviter_performer_id, p_invitee_performer_id,
      NULLIF(btrim(COALESCE(p_message, '')), ''), 'pending'
    ) RETURNING * INTO v_invitation;
  EXCEPTION WHEN unique_violation THEN
    RETURN jsonb_build_object('success', false, 'errorCode', 'pending_invitation');
  END;

  RETURN jsonb_build_object(
    'success', true,
    'invitation', jsonb_build_object(
      'id', v_invitation.id, 'status', v_invitation.status,
      'created_at', v_invitation.created_at
    ),
    'band', jsonb_build_object('id', v_band.id, 'name', v_band.name)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.respond_to_band_invitation(p_invitation_id uuid, p_performer_id uuid, p_decision text)
 RETURNS TABLE(invitation_id uuid, band_id uuid, status text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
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

  IF v_user_type <> 'performer' AND NOT EXISTS (
    SELECT 1 FROM public.admin_role_access ara
    WHERE ara.user_id = v_user_id AND ara.performer_enabled
  ) THEN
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
$function$;

ALTER FUNCTION public.create_band_invitation_atomic(uuid,uuid,uuid,text,text) OWNER TO postgres;
ALTER FUNCTION public.respond_to_band_invitation(uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.create_band_invitation_atomic(uuid,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.respond_to_band_invitation(uuid,uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_band_invitation_atomic(uuid,uuid,uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.respond_to_band_invitation(uuid,uuid,text) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
