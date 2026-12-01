# Supabase function review — 2026-11-30

## Scope and safety

This review uses the SQL/function definitions bundled in the 2026-11-28 integrated project package, including `schema_only_20261125_reference.sql` and the existing migration files. It is a source-package review, not a live database inspection. No Supabase SQL was executed and no Production database was changed.

## Application eligibility

- `public.apply_to_performance_request(...)` checks the request's `target_levels` against the individual performer's `status_level`, checks the application deadline, and performs the existing balance/attempt logic. The reference definition does not independently branch on `performance_requests.reward`.
- `public.apply_to_performance_request_as_band(...)` checks all active band members against `target_levels`. The reference definition also does not independently branch on `reward`.
- The source APIs now reject paid requests (`reward > 0`) for individual performers and band leaders unless their `status_level` is `amateur` or `pro`.
- The new `trg_paid_performance_request_beginner_guard` database trigger prevents inserting or editing a paid request unless `target_levels` is a non-empty list containing only amateur/pro values. This protects against API bypasses and ensures the existing RPC target-level checks cannot treat a paid request as unrestricted or beginner-eligible.
- Existing paid requests that already contain beginner, unknown, or empty target levels are not silently rewritten. The read-only preflight counts them for manual review.
- The reference schema also has `performance_requests_deadline_before_performance`, which strictly requires `application_deadline < performance_date`. Because the UI/API change permits same-day deadlines for sessions, migration `20261130_003_session_deadline_on_performance_day.sql` replaces that constraint with a session-only equality exception. Other request types remain strictly before the event date.

## Coin purchase monthly cap

- Existing `public.complete_stripe_coin_purchase(...)` is the payment-fulfillment RPC: it verifies the Stripe payment tuple, locks the order/user, handles paid-review cases, and credits coins idempotently. It is intentionally unchanged; the monthly cap belongs at order creation, before Checkout is created.
- Existing `payment_orders_one_pending_coin_purchase_per_user_idx` remains in place.
- New `public.create_coin_purchase_order_with_monthly_cap(...)` acquires the existing global mutation-gate lock first, checks the active user, current purchase switch and current coin rate, reuses a matching/pending order, sums current-month pending/paid orders in Asia/Tokyo time, and atomically creates an order only if the configurable cap is not exceeded.
- The default monthly cap is JPY 5,000 per user per calendar month. Admins can change it from 1 to 10,000,000 yen. Pending and successfully paid/review/refunded states count toward the gross monthly purchase amount; failed/cancelled orders do not.
- The new RPC is `SECURITY DEFINER`, owned by `postgres`, and executable only by `service_role`.

## Required deployment sequence

1. Run both read-only preflight scripts against the intended Supabase project and review the results.
2. If the schema matches and no pre-existing conflicting column/function/trigger exists, apply `20261130_001_monthly_coin_purchase_cap.sql` and then `20261130_002_paid_request_beginner_guard.sql`.
3. Run both read-only postflight scripts and inspect any legacy paid requests needing review.
4. Only then deploy the matching source files to the `stripe-sandbox-v48` Preview branch.
5. Do not apply these migrations to Production or deploy to `main` without explicit approval.
