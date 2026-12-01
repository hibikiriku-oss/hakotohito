# Hakotohito Stripe Coin Remediation Package — Simulation & cancellation-UX revision

Date: 2026-11-27  
Base archive: `music-matching_V48_defect_fixes_20261127.zip`  
Embedded Git HEAD: `4da7f84`  
Previously confirmed Production commit: `5074112` (not present in the base archive's embedded Git object database)

## Package status

This package now includes the policy-finalized refund/dispute accounting, deferred internal refunds at the PostgreSQL integer ceiling, cancellation response/UI propagation, and admin reconciliation controls. A deterministic Python scenario simulation was executed successfully (8 scenario groups). This is a **source/migration candidate**, not a live-validated production release.

No SQL was applied to Supabase. No Stripe objects/settings were changed. No GitHub push or Vercel deployment was performed. The coin-purchase feature remains OFF. No build, lint, test-suite, or typecheck was run. The only executed validation was the explicitly requested isolated policy simulation in `simulation/coin_financial_scenarios.py`.

## Final financial policy

### Stripe refunds

1. Only current Stripe Refund objects with `status=succeeded` count toward wallet reversal. Pending, failed, and canceled refunds do not cause clawback.
2. Cumulative target coins are `ceil(cumulative_succeeded_refund_jpy × purchased_coin_amount ÷ original_paid_jpy)`, capped at the original purchased coin amount. Cumulative calculation avoids repeated partial-refund rounding drift.
3. The system claws back available wallet coins without allowing a negative balance. Any shortfall is recorded as coin-denominated debt tied to the purchase order.
4. The account remains on financial hold while any Stripe incident or coin debt remains unreconciled.
5. Hold release requires current Stripe state verification, the correct reversal target posted, zero coin debt, zero paid-but-unfulfilled JPY remainder, and all relevant refund/dispute incidents financially reconciled. Admin incident status (`resolved`/`dismissed`) alone never releases a hold.
6. A full successful refund changes `payment_orders.status` to `refunded`; a partial successful refund changes it to `partially_refunded`, after the full Stripe Refund collection has been verified.

### Disputes / chargebacks

1. All nonterminal statuses keep the account on hold and do not cause clawback.
2. A loss is actionable only when current Stripe status is `lost` and the persisted funds state is `funds_withdrawn`. The reversal target is calculated from cumulative successful refunds plus the verified Dispute amount, proportionally against the original purchase amount with ceiling rounding. A full chargeback therefore reverses the full purchase; a partial Dispute does not automatically over-reverse. If the combined cash-outflow amount exceeds the original order, the system fails closed for manual review.
3. A win is actionable only when current Stripe status is `won` and funds state is `funds_reinstated`. Separate successful refunds still apply.
4. If a dispute becomes won after an earlier loss clawback, the automated path fails closed. A compensating-credit action requires separate audited review; no silent wallet credit occurs.
5. Debt settlement is a separate, idempotent, administrator-attested external settlement event. It moves the amount from `debt_remaining` to `reversed_coin_amount`, preserving `reversed_coin_amount + debt_remaining = target_coin_amount`. It does **not** release hold by itself. A fresh Stripe API reconciliation must run afterward.

### Internal cancellation refunds at integer ceiling

1. A valid cancellation must not fail solely because the recipient's wallet cannot accept the entire refund without exceeding `2,147,483,647`.
2. The full refund is deferred as a unique `coin_refund_liabilities` row; no partial credit is posted.
3. Cancellation state changes can commit while the refund remains pending.
4. The refund appears in `coin_transactions` only when the entire amount fits. The liability is marked settled in the same database transaction as the ledger credit.
5. The admin list/settlement panel allows a retry after sufficient wallet capacity exists. Repeated settlement is idempotent.

## Critical audit corrections added in this revision

- Fixed debt settlement to increase `reversed_coin_amount` as it decreases `debt_remaining`; the table invariant would otherwise reject settlement.
- Replaced the old debt-settlement RPC with an idempotency-key version. The older signature is revoked from `service_role`.
- Debt settlement no longer marks incidents reconciled or releases holds without a new Stripe API check. The hold trigger itself also checks account-level coin debt and paid-but-unfulfilled JPY, so a separate admin incident-status update cannot bypass the hold.
- A refund-only reconciliation marks only incident IDs matched to the current Stripe Refund and Charge collections. It cannot close an open Dispute. A Dispute reconciliation closes only the incident tied to the currently verified Dispute ID. Older/unmatched Dispute incidents and identity-mismatch reconciliation incidents remain open for manual review. Unrelated checkout/payment incidents also remain open and keep the account on hold.
- `payment_orders` refund status is updated only after successful wallet reconciliation, not before validation.
- Stripe PaymentIntent reconciliation requires `status=succeeded`, exact `amount`, exact `amount_received`, currency JPY, and expected Test/Live mode. Refunds are listed by PaymentIntent with pagination; each Refund PaymentIntent is cross-checked, and only terminal Refund states are reconciled. Dispute amount, currency, livemode, and current Dispute ID are also verified; partial disputes claw back only the proportional cumulative refunded-plus-disputed cash outflow.
- `paid_review` orders with no purchase-credit ledger row do not incur coin clawback debt. The remaining paid-but-unfulfilled JPY amount is recorded and keeps the hold active until refunded or separately fulfilled.
- Any successful Refund with a non-JPY currency or invalid amount fails closed instead of being silently omitted from the cumulative total.
- Every direct wallet-credit branch in the V48 individual-match and event-wide cancellation RPCs is redirected through `refund_coin_transaction`, including legacy event/rental fees, accepted and pending direct-invite fees, and the once-only initial event fee.
- `refund_coin_transaction` returns actual credited coins as `refundAmount=0` when deferred and separately reports `refundPendingAmount`.
- Match cancellation, event-wide cancellation, lesson cancellation, account withdrawal, and direct-invitation rejection responses expose pending refunds separately from credited refunds.
- Existing performer/facility cancellation UI messages now say `返金待ち` for deferred amounts and never label those amounts `返金済み`; facility match cancellation now displays the API message.
- Direct-invitation rejection detects source-linked credits and deferred liabilities instead of checking only the legacy refund idempotency key. Withdrawal notifications distinguish deferred direct-invite refunds from completed refunds.
- Event cancellation notices for pending direct-invite refunds no longer claim that no fee was charged or that a refund was completed.
- Admin UI now exposes pending internal refund liabilities, Stripe wallet reconciliation, debt status, and externally settled debt recording followed by a fresh Stripe reconciliation.

## Migrations

Apply only after exact live migration-history and function-definition preflight. Never re-run a migration already recorded as applied.

1. `20261127_001_stripe_mode_and_checkout_kill_switch.sql`
2. `20261127_002_stripe_account_financial_hold.sql`
3. `20261127_003_stripe_paid_review_recovery.sql`
4. `20261127_004_coin_refund_overflow_guard.sql`
5. `20261127_005_stripe_refund_webhook_idempotency.sql`
6. `20261127_006_deferred_internal_coin_refunds.sql`
7. `20261127_007_stripe_refund_dispute_wallet_reconciliation.sql`
8. `20261127_008_cancellation_refund_pending_state.sql`

Migration 008 intentionally uses exact `pg_get_functiondef` string preconditions for the V48 cancellation, notification, and account-withdrawal RPCs. It aborts rather than applying a partial/incorrect rewrite if the live definitions differ. The marker strings were compared offline against the corresponding V48 migration source in the supplied archive; this is not proof of live Production function identity.

## Included source changes

- Stripe checkout/webhook, payment settings, incident, and wallet reconciliation source candidates.
- Admin Stripe wallet reconciliation and debt settlement endpoints.
- Admin pending internal-refund list and settlement endpoint/UI.
- Performer match cancellation API and UI.
- Direct-invitation rejection and account-withdrawal refund status APIs.
- Facility match cancellation API.
- Facility event-wide cancellation API and UI.
- Lesson cancellation API response.
- Simulation script: `simulation/coin_financial_scenarios.py`.
- Updated `PUBLIC_RELEASE_CHECKLIST.md` snapshot.

## Simulation result

Executed `python simulation/coin_financial_scenarios.py`.

`PASS 8 scenario groups`

Covered:
- cumulative refund rounding and monotonic targets;
- repeated Stripe state idempotency;
- available-balance clawback plus coin debt;
- debt settlement accounting invariant and idempotency key;
- dispute pending versus lost/funds-withdrawn policy, including proportional partial-Dispute amounts;
- paid_review without a purchase-credit ledger row: no clawback debt, but remaining paid JPY keeps hold active;
- hold release only with zero debt, zero unfulfilled paid remainder, and no unreconciled incidents;
- integer-ceiling deferred internal refunds and cancellation copy that does not falsely say refunded.

This is a pure Python policy model. It does not execute PostgreSQL migrations, Next.js routes, Stripe API calls, or a real Supabase transaction.

## Remaining blockers before production

1. **Production provenance:** base archive HEAD `4da7f84` is not proven identical to Production commit `5074112`. Compare every included/replaced source file with the exact Production tree.
2. **Live database preflight:** inspect `supabase_migrations.schema_migrations`, `pg_get_functiondef` for every patched routine, table constraints, grants, triggers, and existing liability/reversal records. Migrations 004, 006, and 008 are definition-sensitive and intentionally abort on drift.
3. **Isolated integration:** apply the full migration chain to a disposable Supabase project and use a separate Stripe Test account. Never pair Stripe Test keys with Production Supabase.
4. **Cancellation transaction validation:** execute individual match, event-wide, and lesson cancellations with normal refunds, duplicate retries, and wallet-at-ceiling cases. Confirm cancellation state commits while the pending amount remains visibly pending, and that admin settlement creates exactly one ledger credit.
5. **Stripe event permutations:** test partial/full refunds, multiple refunds, refund.updated ordering, dispute lost/funds_withdrawn, won/funds_reinstated, missing funds events, stale webhook retries, and dispute state changes after prior clawback.
6. **Admin operation controls:** require evidence references in debt-settlement notes, verify operator access, and confirm every financial hold release is preceded by a fresh Stripe API reconciliation.
7. **No live verification:** Stripe Dashboard, live Supabase, and Vercel state were not accessed/changed in this package build.

## Not performed

- No Supabase SQL applied.
- No Stripe objects/settings changed.
- No GitHub commit/push.
- No Vercel deployment.
- No build/lint/test-suite/typecheck.
- Coin purchase remains OFF.


---

## 追加変更：楽器・ジャンル選択肢の集約

2026-11-27の追加要望に基づき、`src/lib/music-options.ts` を追加し、演奏者登録・プロフィール編集、施設募集登録・編集、レッスン募集登録・編集、レッスン一覧、地図検索、施設側演奏者検索で共通の選択肢を参照するようにした。新規登録画面の10楽器・10ジャンルを基準とし、楽器・活動に「オーディエンス（聴衆）」を追加した。その他ジャンルのplaceholderは「例：ダンス、 ジャグリング、 マジック」に統一した。

既存保存データ、API、DBスキーマは変更しない。旧選択肢は編集画面のカスタム値として保持する。詳細は `docs/20261127_MUSIC_OPTION_CONSOLIDATION.md` を参照。

---

## 2026-11-28 approved policy and final static hardening

The user approved the refund / partial-refund / chargeback / insufficient-balance / financial-hold policy. The integrated project adds migration `20261127_012_paid_review_failed_refund_recovery.sql` and source changes for:
- PaymentIntent-wide Refund/Dispute inspection during `paid_review` recovery, with PaymentIntent and latest Charge amount/currency/mode validation.
- A fail-closed recovery path for `paid_review` orders whose Refund objects are all definitively `failed`/`canceled`, after admin incident reconciliation. Successful/pending refunds and any Dispute remain blocked.
- Restricting Stripe Live mode to Vercel Production deployments only.
- Bounded UUID keyset pagination for the coin-purchase kill-switch Session sweep; incomplete scans are not reported as successful.

See `docs/20261128_STRIPE_COIN_PURCHASE_FINAL_AUDIT_AND_ROLLOUT.md` for the full static audit, migration chain 003–012, Test-mode test plan, stop conditions, and explicit unverified items.

Status remains **candidate only**. No database or Stripe changes, real payment/webhook test, Push, Deploy, or local checks were performed. Coin purchase remains OFF.


- Failed/canceled Refund recovery also covers a webhook-fallback `refund_reconciliation:` incident only when the fallback stored a Refund object ID and the server re-fetches Stripe's current object, verifies PaymentIntent/amount/currency/mode, and confirms both identity flags are false.
