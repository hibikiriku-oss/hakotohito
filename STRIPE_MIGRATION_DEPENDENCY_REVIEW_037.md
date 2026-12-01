# Stripe migrations 003–017 dependency review — revision 037

This is a static dependency review of the matching 2026-11-27 integrated project migrations. It is not evidence that any migration is applied in the user's Supabase project.

| Order | Migration | Required prior state / purpose | Important stop condition |
|---:|---|---|---|
| 003 | Stripe mode + Checkout kill switch | Existing `payment_feature_settings`, `payment_orders`, `stripe_webhook_events`; adds purchase generation, mode snapshots, kill-switch and Checkout/Dispute RPCs | Preserve `coin_purchase_enabled=false`; confirm mode/project-ref isolation |
| 004 | Account financial hold | Existing `users`, `payment_orders`, `stripe_payment_incidents`, `coin_transactions`, `payment_feature_settings`, global mutation-gate triggers, and `complete_match_with_fee(uuid,text)` | Fails if financial base tables or required trigger/RPC are missing |
| 005 | Paid-review recovery | Requires 004 financial-hold table and incident schema | Paid-review release must remain blocked by unresolved incidents/holds |
| 006 | Refund overflow guard | Replaces existing `refund_coin_transaction(uuid,text)` by exact body marker | Function body mismatch = stop |
| 007 | Webhook idempotency | Replaces existing `complete_stripe_coin_purchase(uuid,text,text,integer,text)` by exact body marker | Function body mismatch = stop |
| 008 | Deferred internal coin refunds | Requires 006 refund RPC and coin refund liability base tables/columns | Function body mismatch / incompatible liability schema = stop |
| 009 | Wallet Refund/Dispute reconciliation | Requires 004 hold structures and 008 liability/refund state; creates order reversal and financial action tables/RPCs | Do not reconcile ambiguous/multiple disputes or mismatched Stripe identities |
| 010 | Cancellation refund pending state | Requires 008/009 tables and RPCs; replaces cancellation/debt/hold functions | Existing wrapper/function body mismatch = stop |
| 011 | Refund ordering/deferred amount semantics | Requires 008/009/010 refund state and order columns | Function body mismatch = stop |
| 012 | Paid-review failed-refund recovery | Requires 004/005/009 incident, reversal, recovery structures | Existing paid-review function shape mismatch = stop |
| 013 | Preserve independent financial holds | Requires 004–012, especially exact 009 wallet RPC | Exact function marker mismatch = stop; never overwrite manual/unrelated holds |
| 014 | Atomic Refund verification + identity guard | Requires 004/005/012 functions and exact `payment_orders` PI identity | Exact function marker mismatch = stop; this package contains corrected `v_fallback` declaration |
| 015 | Terminal no-funds Dispute reconciliation | Requires 009 wallet RPC and 012/014 paid-review RPC; adds `dispute_no_funds` action and constraints | Only `warning_closed`/`prevented` with live empty balance transaction list; otherwise stop |
| 016 | Scope purchase generation guard | Replaces 004 `activate_stripe_webhook_reconciliation_hold` | Historical Refund/Dispute requires exact stored PaymentIntent; generation gate remains on Checkout fulfillment |
| 017 | Global external settlement idempotency | Requires 009/010 debt action schema and `settle_stripe_coin_order_debt(uuid,text,integer,text,text)` | Any duplicate `debt_settled` idempotency key blocks index creation and requires manual review |

## Existing schema / migration history caveats
- The 2026-11-28 schema-only restore candidate is not a live DB and is not a complete proof of the final 003–017 state. It contains some Stripe base tables/functions but lacks later columns/tables from the advanced package.
- Schema-only dumps do not preserve the Supabase migration ledger. `supabase_migrations.schema_migrations` must be checked separately in the actual target project.
- 20261127_001 and _002 may already be represented in the restored schema and their ledger state is unknown. Do not replay them blindly.
- The 11/29 merged source tree already has migrations 013–017. In this revision, all five SQL files are byte-identical to the matching 11/29 merged project copy; they are provided in the overlay to ensure the source and latest audited set stay aligned.
- The five updated TypeScript/TSX files in this overlay are byte-identical to the latest 036 audit versions in the merged 11/29 project.

## Recommended validation sequence
1. Confirm target Project Ref in Supabase Dashboard; pre-deployment validation must use the isolated test project only.
2. Run `supabase/STRIPE_MIGRATION_PREFLIGHT_READ_ONLY.sql`; it makes catalog reads only.
3. Review the migration ledger and current function definitions for all exact-body-guard migrations.
4. Confirm the global debt-settlement duplicate query returns zero rows before 017.
5. Apply only missing migrations in the exact order 003–017 after explicit approval; never rerun a partially applied migration.
6. Run postflight checks and verify purchase kill switch remains false.
7. Only after the test schema passes, prepare deployment and LINE test. Production database changes require separate explicit approval.

No SQL has been run by this review.
