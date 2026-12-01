-- READ ONLY: run only after the monthly-cap migration has been approved/applied.
SELECT column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'payment_feature_settings'
  AND column_name = 'monthly_coin_purchase_limit_jpy';

SELECT id, coin_purchase_enabled, monthly_coin_purchase_limit_jpy, updated_at
FROM public.payment_feature_settings
WHERE id = 1;

SELECT to_regprocedure('public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,text,text,jsonb)') AS monthly_cap_rpc;

SELECT p.oid::regprocedure AS function_signature,
       pg_get_userbyid(p.proowner) AS function_owner,
       p.prosecdef AS security_definer,
       p.proacl AS function_acl
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'create_coin_purchase_order_with_monthly_cap';
