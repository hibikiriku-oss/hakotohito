-- READ ONLY: inspect the target Supabase database before applying
-- 20261130_001_monthly_coin_purchase_cap.sql.
SELECT
  to_regclass('public.payment_feature_settings') AS payment_feature_settings_table,
  to_regclass('public.payment_orders') AS payment_orders_table,
  to_regclass('public.users') AS users_table,
  to_regclass('public.coin_rate_settings') AS coin_rate_settings_table,
  to_regprocedure('public.create_coin_purchase_order_with_monthly_cap(uuid,integer,integer,integer,text,text,jsonb)') AS monthly_cap_rpc;

SELECT column_name, data_type, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema = 'public'
  AND table_name = 'payment_feature_settings'
ORDER BY ordinal_position;

SELECT id, coin_purchase_enabled,
       CASE WHEN EXISTS (
         SELECT 1 FROM information_schema.columns
         WHERE table_schema = 'public' AND table_name = 'payment_feature_settings'
           AND column_name = 'monthly_coin_purchase_limit_jpy'
       ) THEN 'column_present' ELSE 'column_missing' END AS monthly_cap_column_state
FROM public.payment_feature_settings
WHERE id = 1;

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'public' AND tablename = 'payment_orders'
  AND indexname LIKE '%pending%coin%';

SELECT p.oid::regprocedure AS function_signature,
       pg_get_userbyid(p.proowner) AS function_owner,
       p.prosecdef AS security_definer,
       p.proacl AS function_acl
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN ('complete_stripe_coin_purchase', 'create_coin_purchase_order_with_monthly_cap')
ORDER BY p.proname;
