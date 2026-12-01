# Hakotohito 統合フルプロジェクト作成状況（2026-11-27）

## 基準資料
- V48 project archive: `music-matching_V48_defect_fixes_20261127.zip`（embedded HEAD 4da7f84。worktree内に既存変更あり）
- Stripe remediation overlay: `Hakotohito_Stripe_Coin_Remediation_Package_OptionConsolidation_20261127.zip`
- DB schema reference: `schema_only.sql`（2026-11-25 snapshot）

## 統合内容
- V48プロジェクト全体（package.json、package-lock.json、Next.js設定、public、既存src、Supabase既存migration、docs、Gitメタデータ）を基礎として保持。
- Stripe修正パッケージのsrc、simulation、docsを上書き／追加統合。既存の同名docsがある場合は `_stripe_remediation` サフィックスで保存。
- Stripe Test用環境例を `.env.stripe-test.example` として追加。既存 `.env.example` は保持。
- 音楽選択肢共通化 `src/lib/music-options.ts` と関連画面変更を統合。
- `schema_only.sql`（2026-11-25 snapshot）を `supabase/reference/schema_only_20261125_reference.sql` として参照資料に同梱（適用用migrationではない）。
- 空の `20261127_008_cancellation_refund_pending_state.sql.tmp` は実行対象から除外。

## Migration番号の衝突回避
V48には次のmigrationが既に存在：
- `20261127_001_restore_event_cancellation_notification_outbox_rpc.sql`
- `20261127_002_fix_performance_request_delete_dependencies.sql`

Stripe overlayの元001〜008を、既存ファイルを保持したまま003〜010へリナンバーした。SQL本文は変更していない。

| Stripe overlay original | Integrated filename |
|---|---|
| `20261127_001_stripe_mode_and_checkout_kill_switch.sql` | `20261127_003_stripe_mode_and_checkout_kill_switch.sql` |
| `20261127_002_stripe_account_financial_hold.sql` | `20261127_004_stripe_account_financial_hold.sql` |
| `20261127_003_stripe_paid_review_recovery.sql` | `20261127_005_stripe_paid_review_recovery.sql` |
| `20261127_004_coin_refund_overflow_guard.sql` | `20261127_006_coin_refund_overflow_guard.sql` |
| `20261127_005_stripe_refund_webhook_idempotency.sql` | `20261127_007_stripe_refund_webhook_idempotency.sql` |
| `20261127_006_deferred_internal_coin_refunds.sql` | `20261127_008_deferred_internal_coin_refunds.sql` |
| `20261127_007_stripe_refund_dispute_wallet_reconciliation.sql` | `20261127_009_stripe_refund_dispute_wallet_reconciliation.sql` |
| `20261127_008_cancellation_refund_pending_state.sql` | `20261127_010_cancellation_refund_pending_state.sql` |

## 追加修正（2026-11-27 follow-up static audit）
- `20261127_011_stripe_refund_ordering_and_deferred_amount_semantics.sql` を追加。
- 内部コイン返金の残高上限超過時に、未加算額を返金済み額として返していた応答を修正し、`refundAmount=0` / `refundPendingAmount=全額` に分離。
- `payment_orders`の返金状態をWebhookのevent.created順に更新するRPCを追加し、古いイベントの巻き戻りを防止。同一秒の異なるイベントは自動順序決定せず、要照合として扱う。
- `src/app/api/stripe/webhook/route.ts` を上記RPC経由に変更。
- 詳細：`docs/20261127_FOLLOWUP_STRIPE_STATIC_AUDIT.md`。

## 未完了・未検証事項（重要）
1. Production commit `5074112` とV48 ZIP embedded HEAD `4da7f84` の正確なソース同一性は未証明。ZIP内Git作業ツリーには既存変更があるため、今回の統合はその変更を保持したアーカイブ基準。
2. 本番Supabaseのmigration適用履歴・実関数定義・権限・trigger状態との照合は未実施。schema_only.sqlは2026-11-25 snapshotであり最新DB保証ではない。
3. Stripe Test用の別SupabaseプロジェクトでSQLを実適用していない。Stripe API実決済／Webhook再送／返金／Dispute／キャンセルAPI統合テストも未実施。
4. ソース統合後の依存関係・型・Next.js build検証は未実施（ユーザーのローカルチェック禁止方針に従い、build/lint/test/typecheckを実行していない）。
5. 元Stripeパッケージの独立Python policy simulationは8シナリオPASSと記載されているが、PostgreSQLやStripeの実動作を証明しない。今回の統合物に対して再実行していない。
6. 返金／チャージバックの金融hold解除とdebt ledgerのDB整合性、全debit writer網羅、cancel UI全経路の `refundPending` 表示は実DB統合検証が必要。
7. 本番コイン購入機能はOFFを維持すること。Stripe TestキーをProduction Supabaseに接続しないこと。

## 作業状態
- ファイル統合・migration番号衝突回避：完了
- 本番DB／Stripe／GitHub／Vercel変更：なし
- build／lint／test-suite／typecheck：未実施
- 判定：**統合フルプロジェクト候補。デプロイ可能な最終版とは未判定。**

## 2026-11-28 approved Stripe coin-purchase completion
- User approved the refund / partial-refund / chargeback / insufficient-balance / financial-hold policy.
- Added `20261127_012_paid_review_failed_refund_recovery.sql` to allow a paid_review order to recover after every associated Refund is definitively failed/canceled and an administrator has reconciled the incident. Successful/pending refunds and all disputes remain hard stops.
- Expanded paid_review Stripe verification from latest Charge-only to all Refund/Dispute objects associated with the PaymentIntent; added exact PaymentIntent and latest Charge amount/currency/mode checks.
- Prohibited Stripe Live mode in local/development runtimes.
- Made the purchase kill-switch pending Session sweep use bounded UUID keyset pagination and fail closed when the 50,000-row scan limit is reached.
- Updated `PUBLIC_RELEASE_CHECKLIST.md` and added `docs/20261128_STRIPE_COIN_PURCHASE_FINAL_AUDIT_AND_ROLLOUT.md`.
- Package status: source/migration candidate completed. No Supabase SQL, Stripe configuration/API, live transaction, GitHub Push, Vercel Deploy, build, lint, test-suite, typecheck, or local check was run. Coin purchase remains OFF.
