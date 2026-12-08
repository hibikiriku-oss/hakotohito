BEGIN;

SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $preflight$
BEGIN
  IF to_regclass('public.users') IS NULL THEN
    RAISE EXCEPTION 'public.users is missing';
  END IF;
  IF to_regprocedure('public.set_initial_coin_balance()') IS NULL THEN
    RAISE EXCEPTION 'set_initial_coin_balance() is missing';
  END IF;
  IF to_regprocedure('public.acquire_global_mutation_gate_trigger()') IS NULL THEN
    RAISE EXCEPTION 'global mutation gate trigger function is missing';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'users'
      AND column_name = 'proxy_role'
  ) THEN
    RAISE EXCEPTION 'users.proxy_role already exists; inspect schema before applying';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'users'
      AND column_name = 'line_user_id' AND is_nullable = 'NO'
  ) THEN
    RAISE EXCEPTION 'users.line_user_id is not in the expected NOT NULL state';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'users'
      AND column_name = 'user_type'
  ) OR NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'users'
      AND column_name = 'coin_balance'
  ) THEN
    RAISE EXCEPTION 'Required users columns are missing';
  END IF;
END;
$preflight$;

ALTER TABLE public.users
  ADD COLUMN proxy_role text;

ALTER TABLE public.users
  ALTER COLUMN line_user_id DROP NOT NULL;

ALTER TABLE public.users
  ADD CONSTRAINT users_proxy_identity_consistency_check
  CHECK (
    (line_user_id IS NOT NULL AND proxy_role IS NULL)
    OR
    (line_user_id IS NULL AND proxy_role IS NOT NULL AND proxy_role IN ('facility', 'performer'))
  );

CREATE UNIQUE INDEX users_proxy_role_unique
  ON public.users (proxy_role)
  WHERE proxy_role IS NOT NULL;

CREATE OR REPLACE FUNCTION public.set_initial_coin_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_line_hash text;
  v_inserted_count integer;
BEGIN
  IF NEW.line_user_id IS NULL THEN
    IF NEW.proxy_role = 'performer' AND NEW.user_type = 'performer' THEN
      NEW.coin_balance := 100;
    ELSIF NEW.proxy_role = 'facility' AND NEW.user_type = 'facility' THEN
      NEW.coin_balance := 300;
    ELSE
      RAISE EXCEPTION 'Invalid proxy account identity';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.proxy_role IS NOT NULL THEN
    RAISE EXCEPTION 'LINE accounts cannot have proxy_role';
  END IF;

  v_line_hash := encode(
    public.digest(NEW.line_user_id, 'sha256'),
    'hex'
  );

  INSERT INTO public.line_registration_history (
    line_user_id_hash,
    first_registered_at,
    last_registered_at,
    registration_count
  )
  VALUES (v_line_hash, now(), now(), 1)
  ON CONFLICT (line_user_id_hash) DO NOTHING;

  GET DIAGNOSTICS v_inserted_count = ROW_COUNT;

  IF v_inserted_count = 1 THEN
    IF NEW.user_type = 'performer' THEN
      NEW.coin_balance := 100;
    ELSIF NEW.user_type = 'facility' THEN
      NEW.coin_balance := 300;
    ELSE
      NEW.coin_balance := 0;
    END IF;
  ELSE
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
$function$;

ALTER FUNCTION public.set_initial_coin_balance() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.set_initial_coin_balance() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_initial_coin_balance() TO service_role;

CREATE TABLE public.proxy_operation_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  token_hash text NOT NULL UNIQUE
    CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  admin_line_user_id text NOT NULL,
  admin_user_id uuid NOT NULL REFERENCES public.users(id),
  target_user_id uuid NOT NULL REFERENCES public.users(id),
  target_role text NOT NULL CHECK (target_role IN ('facility', 'performer')),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  last_used_at timestamptz,
  CONSTRAINT proxy_operation_sessions_expiry_check
    CHECK (expires_at > created_at)
);

CREATE INDEX proxy_operation_sessions_target_idx
  ON public.proxy_operation_sessions (target_user_id, expires_at DESC);

CREATE INDEX proxy_operation_sessions_admin_idx
  ON public.proxy_operation_sessions (admin_user_id, created_at DESC);

CREATE TABLE public.proxy_operation_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid REFERENCES public.proxy_operation_sessions(id) ON DELETE SET NULL,
  admin_line_user_id text NOT NULL,
  admin_user_id uuid NOT NULL REFERENCES public.users(id),
  target_user_id uuid NOT NULL REFERENCES public.users(id),
  target_role text NOT NULL CHECK (target_role IN ('facility', 'performer')),
  action text NOT NULL CHECK (length(action) BETWEEN 1 AND 120),
  request_method text,
  request_path text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(metadata) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX proxy_operation_audit_target_idx
  ON public.proxy_operation_audit_logs (target_user_id, created_at DESC);

CREATE INDEX proxy_operation_audit_admin_idx
  ON public.proxy_operation_audit_logs (admin_user_id, created_at DESC);

ALTER TABLE public.proxy_operation_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.proxy_operation_audit_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.proxy_operation_sessions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.proxy_operation_audit_logs FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.proxy_operation_sessions TO service_role;
GRANT ALL ON TABLE public.proxy_operation_audit_logs TO service_role;

CREATE TRIGGER trg_global_mutation_gate
BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
ON public.proxy_operation_sessions
FOR EACH STATEMENT
EXECUTE FUNCTION public.acquire_global_mutation_gate_trigger();

CREATE TRIGGER trg_global_mutation_gate
BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
ON public.proxy_operation_audit_logs
FOR EACH STATEMENT
EXECUTE FUNCTION public.acquire_global_mutation_gate_trigger();

NOTIFY pgrst, 'reload schema';

COMMIT;