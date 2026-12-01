-- Hakotohito Stripe migration preflight (READ ONLY)
-- Run this against the intended Supabase project BEFORE applying any migration.
-- This script performs catalog reads only. It does not create, alter, or update objects.

SELECT current_database() AS database_name, current_user AS database_role,
       current_setting('server_version') AS postgres_version;

-- 1) Migration ledger presence and Stripe migration history.
SELECT to_regclass('supabase_migrations.schema_migrations') AS migration_ledger;
DO $ledger$
DECLARE
  v_versions text;
BEGIN
  IF to_regclass('supabase_migrations.schema_migrations') IS NULL THEN
    RAISE NOTICE 'STOP: supabase_migrations.schema_migrations is not visible. Confirm migration history using the Supabase Dashboard/CLI before proceeding.';
  ELSE
    EXECUTE $q$
      SELECT string_agg(version::text, E'\n' ORDER BY version::text)
      FROM supabase_migrations.schema_migrations
      WHERE version::text LIKE '20261127%'
    $q$ INTO v_versions;
    RAISE NOTICE '20261127 migration versions recorded:%', COALESCE(E'\n' || v_versions, ' (none found)');
  END IF;
END;
$ledger$;

-- 2) Required Stripe base tables and dependent tables.
WITH required(name, introduced_by) AS (
  VALUES
    ('payment_feature_settings','pre-existing base schema'),
    ('payment_orders','pre-existing base schema'),
    ('stripe_webhook_events','pre-existing base schema'),
    ('stripe_payment_incidents','pre-existing base schema'),
    ('stripe_payment_incident_actions','pre-existing base schema / legacy admin actions'),
    ('stripe_account_financial_holds','004'),
    ('stripe_payment_incident_financial_actions','004'),
    ('stripe_paid_review_recovery_actions','005'),
    ('coin_refund_liabilities','008'),
    ('coin_refund_liability_actions','008'),
    ('stripe_coin_order_reversals','009'),
    ('stripe_coin_financial_actions','009')
)
SELECT required.name, required.introduced_by,
       to_regclass('public.' || required.name) IS NOT NULL AS exists
FROM required
ORDER BY required.name;

-- 3) Required function signatures. A false row is a STOP condition for the
-- migration(s) that depend on that function. This list is not a substitute for
-- comparing full pg_get_functiondef() bodies where migrations use text guards.
WITH required(signature, migration_dependency) AS (
  VALUES
    ('public.set_coin_purchase_enabled(boolean,text)', '003'),
    ('public.coin_purchase_generation_is_active(bigint)', '003'),
    ('public.attach_coin_purchase_checkout_session(uuid,text,text,bigint)', '003'),
    ('public.update_stripe_coin_order_dispute_state(uuid,text,text,text,integer,bigint,text,text)', '003'),
    ('public.refresh_stripe_account_financial_hold_for_incident()', '004'),
    ('public.activate_stripe_webhook_reconciliation_hold(uuid,text,text,bigint,text,text,text,jsonb)', '004 / 016'),
    ('public.reconcile_stripe_payment_incident_financially(uuid,text,text,boolean)', '004 / 014'),
    ('public.release_stripe_paid_review_order(uuid,text,text)', '005 / 014 / 015'),
    ('public.refund_coin_transaction(uuid,text)', '006 / 008'),
    ('public.complete_stripe_coin_purchase(uuid,text,text,integer,text)', '007'),
    ('public.settle_coin_refund_liability(uuid,text,text)', '008'),
    ('public.reconcile_stripe_coin_order_wallet(uuid,text,text,bigint,bigint,text,text[],text[],text,text,boolean,text)', '009 / 013 / 015'),
    ('public.settle_stripe_coin_order_debt(uuid,text,integer,text,text)', '009 / 010 / 017'),
    ('public.apply_stripe_coin_order_refund_event(uuid,text,bigint,bigint,bigint,text)', '011'),
    ('public.complete_paid_review_fulfillment_hold(uuid,text)', '012')
)
SELECT signature, migration_dependency,
       to_regprocedure(signature) IS NOT NULL AS exists
FROM required
ORDER BY migration_dependency, signature;

-- 4) Critical columns needed by the Stripe overlay.
WITH required(table_name, column_name, introduced_by) AS (
  VALUES
    ('payment_feature_settings','coin_purchase_generation','003'),
    ('payment_feature_settings','coin_purchase_enabled','pre-existing base schema'),
    ('payment_orders','payer_user_id','pre-existing base schema'),
    ('payment_orders','payment_type','pre-existing base schema'),
    ('payment_orders','stripe_payment_intent_id','pre-existing base schema'),
    ('payment_orders','stripe_checkout_session_id','pre-existing base schema'),
    ('payment_orders','coin_purchase_generation','003'),
    ('payment_orders','stripe_dispute_id','pre-existing base schema'),
    ('payment_orders','stripe_dispute_status','pre-existing base schema'),
    ('payment_orders','stripe_dispute_funds_state','003'),
    ('stripe_payment_incidents','financial_status','004'),
    ('stripe_payment_incidents','stripe_event_id','pre-existing base schema'),
    ('stripe_payment_incidents','stripe_event_created','pre-existing base schema'),
    ('stripe_coin_order_reversals','debt_remaining','009'),
    ('stripe_coin_order_reversals','unfulfilled_paid_amount_jpy','009'),
    ('stripe_coin_financial_actions','idempotency_key','010')
)
SELECT r.table_name, r.column_name, r.introduced_by,
       EXISTS (
         SELECT 1 FROM information_schema.columns c
         WHERE c.table_schema='public' AND c.table_name=r.table_name AND c.column_name=r.column_name
       ) AS exists
FROM required r
ORDER BY r.table_name, r.column_name;

-- 5) Critical constraints/indexes used by the later migrations.
SELECT c.relname AS table_name, con.conname AS constraint_name,
       pg_get_constraintdef(con.oid) AS definition
FROM pg_constraint con
JOIN pg_class c ON c.oid=con.conrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='public'
  AND c.relname IN ('payment_orders','stripe_payment_incidents',
                    'stripe_coin_order_reversals','stripe_coin_financial_actions')
ORDER BY c.relname, con.conname;

SELECT schemaname, tablename, indexname, indexdef
FROM pg_indexes
WHERE schemaname='public'
  AND tablename IN ('payment_orders','stripe_coin_order_reversals','stripe_coin_financial_actions')
ORDER BY tablename, indexname;

-- 5b) Migration 017 preflight: any returned row blocks the global unique index.
-- This query is available only after migration 010 adds idempotency_key and
-- before migration 017 creates the global unique index.
DO $external_reference_preflight$
DECLARE
  v_duplicates bigint;
BEGIN
  IF to_regclass('public.stripe_coin_financial_actions') IS NULL THEN
    RAISE NOTICE 'stripe_coin_financial_actions is not installed yet; run this duplicate-reference check after migration 009/010 and before 017';
  ELSIF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='stripe_coin_financial_actions' AND column_name='idempotency_key') THEN
    RAISE NOTICE 'idempotency_key is not installed yet; run this duplicate-reference check after migration 010 and before 017';
  ELSE
    EXECUTE $q$
      SELECT COUNT(*) FROM (
        SELECT idempotency_key
        FROM public.stripe_coin_financial_actions
        WHERE action='debt_settled' AND idempotency_key IS NOT NULL
        GROUP BY idempotency_key HAVING COUNT(*)>1
      ) d
    $q$ INTO v_duplicates;
    RAISE NOTICE 'duplicate debt_settled external reference keys=%', v_duplicates;
    IF v_duplicates>0 THEN
      RAISE NOTICE 'STOP: resolve duplicates manually before migration 017; do not delete or rewrite settlement history automatically';
    END IF;
  END IF;
END;
$external_reference_preflight$;

-- 6) Current purchase kill switch. The expected result before any test/deploy
-- is coin_purchase_enabled=false. Do not enable purchases during this audit.
DO $purchase_kill_switch$
DECLARE
  v_enabled boolean;
  v_generation bigint;
BEGIN
  IF to_regclass('public.payment_feature_settings') IS NULL THEN
    RAISE NOTICE 'STOP: public.payment_feature_settings is missing';
  ELSIF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='payment_feature_settings' AND column_name='coin_purchase_generation') THEN
    RAISE NOTICE 'coin_purchase_generation is not installed yet; apply/verify migration 003 before checking the active generation';
  ELSE
    EXECUTE 'SELECT coin_purchase_enabled, coin_purchase_generation FROM public.payment_feature_settings WHERE id=1'
      INTO v_enabled, v_generation;
    RAISE NOTICE 'coin_purchase_enabled=%, coin_purchase_generation=%', v_enabled, v_generation;
    IF v_enabled IS DISTINCT FROM false THEN
      RAISE NOTICE 'STOP: coin_purchase_enabled must remain false';
    END IF;
  END IF;
END;
$purchase_kill_switch$;

-- Manual mandatory checks not expressible safely as a generic read-only query:
-- * Confirm exact Supabase Project Ref in Dashboard.
-- * Confirm 003-017 migration ledger history and no partially applied migration.
-- * For 006, 007, 010, 011, 012, 013, 014, 015 and 016 compare the live
--   pg_get_functiondef() with each migration's guarded source markers.
-- * For 017, check duplicate debt_settled idempotency_key values before index creation.
-- * If any required table/column/function is absent or any result differs from
--   the expected baseline, STOP. Do not run migrations or attempt DROP/recreate.
