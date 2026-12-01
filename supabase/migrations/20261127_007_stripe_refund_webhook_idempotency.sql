-- A refund event can advance a previously paid order to refunded/partially_refunded.
-- Later duplicate checkout-success events must remain idempotent and must not fail forever.
BEGIN;
SELECT pg_advisory_xact_lock(2147483000, 20261116);

DO $patch_fulfillment$
DECLARE
  v_oid oid := to_regprocedure('public.complete_stripe_coin_purchase(uuid,text,text,integer,text)');
  v_definition text;
  v_old text := 'IF v_order.status IN (''paid'',''paid_review'') THEN';
  v_new text := 'IF v_order.status IN (''paid'',''paid_review'',''partially_refunded'',''refunded'') THEN';
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'complete_stripe_coin_purchase(uuid,text,text,integer,text) is missing'; END IF;
  v_definition := pg_get_functiondef(v_oid);
  IF position(v_new IN v_definition)>0 THEN
    RAISE EXCEPTION 'Refund-aware fulfillment idempotency appears already installed; inspect migration history';
  END IF;
  IF position(v_old IN v_definition)=0 THEN
    RAISE EXCEPTION 'complete_stripe_coin_purchase status branch differs from audited V48 contract';
  END IF;
  EXECUTE replace(v_definition,v_old,v_new);
END;
$patch_fulfillment$;

COMMIT;
