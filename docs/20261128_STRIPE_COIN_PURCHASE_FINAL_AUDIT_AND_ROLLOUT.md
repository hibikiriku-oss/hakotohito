# Stripeコインチャージ最終監査・修正記録・反映手順

最終更新：2026-11-28  
基準ソース：2026-11-27統合プロジェクトZIP（埋込Git HEAD `4da7f84`）  
今回の承認：返金・一部返金・チャージバック・残高不足・金融holdの処理方針を2026-11-28にユーザー承認済み。

## 1. 結論と位置付け

- コインチャージ方式は、固定Payment Linkをアプリ画面に貼る方式ではなく、サーバーが購入注文を作成してStripe Checkout Sessionを発行し、Stripe Webhookで決済完了を確認してからコインを付与する方式とする。
- 購入完了画面へのリダイレクトだけではコインを付与しない。
- 注文ID・ユーザー・金額・通貨・購入コイン数・購入レート・購入世代・Checkout Session・PaymentIntentを注文単位で照合する。
- Webhook署名、Test/Liveモード、冪等性、イベント順序、注文との結び付け、残高上限、返金・紛争、金融holdを含むソース・SQL候補を統合した。
- paid成功Webhookでは購入世代metadataを必須とし、注文のpayer ID・coin amountとも照合する。
- 本パッケージは**修正候補の完成版**であり、Supabase／Stripe Test／Vercelでの実行検証を完了した本番リリース版ではない。購入機能はOFFのまま維持する。

## 2. 1・2・3の確認結果

### 1. `/api/stripe/webhook`

確認した主な実装：
- raw request bodyと`stripe-signature`を使ったHMAC SHA-256署名検証。タイムスタンプ許容幅は300秒。
- イベントの`livemode`と環境設定のTest/Live一致確認。
- Webhook event claim RPC、processing token、lease fencing、重複配信の処理。
- `checkout.session.completed`／`checkout.session.async_payment_succeeded`で`payment_status=paid`を確認し、注文・Session・PaymentIntent・JPY金額を照合して`complete_stripe_coin_purchase`を呼ぶ。
- `checkout.session.expired`／`checkout.session.async_payment_failed`は未払い注文の状態だけを更新。
- Refund／DisputeイベントはPaymentIntentと注文を特定し、イベント時刻順序を確認してincidentとして記録。自動照合不能時は金融holdを有効化し、Webhookを失敗応答にして再送対象とする。
- Stripe Refund一覧はページネーションを最後まで取得し、個別RefundとChargeのincidentを記録する。

### 2. 注文とStripe決済の紐付け

確認した主な実装：
- `payment_orders`へ購入注文を先に保存し、金額・コイン数・円換算レート・購入世代を固定。
- ユーザーごとのpending注文を一件に制限する部分ユニークindex。
- Checkout Session作成時にStripe idempotency keyを使用。
- Checkout Session URLは`https://checkout.stripe.com/`のみ許可し、DB RPCで注文へ原子的に紐付け。
- 既存Sessionの再利用、期限切れSessionの処理、Session ID保存失敗時の二重Session作成抑止。
- 購入者本人のLINE ID tokenからサーバー側でユーザーを確定し、クライアント送信user IDは信用しない。
- Checkout完了画面は本人のSessionのみ状態参照でき、Webhookが未完了なら購入状態をpendingとして表示。

### 3. 返金・二重付与・決済失敗

確認した主な実装：
- コイン付与はDB関数内で残高更新・`coin_transactions`記録・注文paid化を一つのtransactionで実行。
- `stripe_purchase:<order_id>`を付与冪等キーとして利用。
- 既に付与済みの注文は同じSession／PaymentIntent／金額と一致する場合のみ再処理成功とする。
- 残高上限を超える決済成功は`paid_review`へ隔離し、コインを付与しない。
- Refundは現在Stripe上で`succeeded`の累計額だけをコイン返還対象とする。pending／failed／canceledは返還対象に含めない。
- 累計返還コインは`ceil(成功済み返金JPY × 購入コイン数 ÷ 元購入JPY)`。累計値で計算し、部分返金の丸め誤差が積み上がらないようにする。
- 残高から回収できる分だけ回収し、不足分は購入注文に紐付くコイン債務として記録。残高を負数にしない。
- Dispute審査中は自動回収しない。`lost`かつ`funds_withdrawn`の両方が確認できた場合のみ、成功済み返金額と紛争額を合算して比例回収。`won`かつ`funds_reinstated`では紛争分を回収対象にしない。
- 敗訴後に勝訴へ変化した場合、過去の回収を自動でコイン再付与せず、個別照合へ送る。
- 金融holdは未照合incident、コイン債務、未付与決済残額のいずれかがある間維持する。管理画面の「対応済み」等の業務ステータスだけでは解除しない。
- 債務の外部精算は一意キー付きで記録し、債務残高を更新するだけではholdを解除しない。Stripe最新状態の再照合を必須とする。

## 3. 今回の追加修正

### A. paid_review再処理時のPaymentIntent全体照合

旧コードは`latest_charge`に紐付くRefund／Disputeのみを列挙していた。PaymentIntent単位で関連する全Refund／Disputeを取得し、すべての関連オブジェクトを確認するよう変更した。PaymentIntentの`amount`、`amount_received`、通貨、livemodeに加え、latest ChargeのPaymentIntent・金額・通貨・livemodeも注文と照合する。

### B. failed／canceled Refundでpaid_reviewが永久停止する経路を修正

監査で、決済は成功しているがRefundが最終的に`failed`／`canceled`となった場合、コイン返還は不要なのに、incident reconciliationとpaid_review再処理が全Refund履歴を一律に拒否し、購入コインを付与できないままholdが残る経路を確認した。

修正：
- `20261127_012_paid_review_failed_refund_recovery.sql`を追加。既存の未付与決済残額を、全Refund failed/canceled・Disputeなし・債務なしをサーバー照合した後の実コイン付与と同一transactionで精算し、account holdを再計算する。
- Stripe Dashboardで失敗・取消状態を確認した管理者のみ、`refund:<id>` incidentを金融照合済みにできる。
- `paid_review`再処理RPCは、金融照合済みで、かつ`object_status`が`failed`または`canceled`のRefund incidentに限り許容する。
- 過去にwallet照合が先行し、未付与決済残額が`stripe_coin_order_reversals.unfulfilled_paid_amount_jpy`に残っている場合も、現在のRefund全件がfailed/canceled、Disputeなし、他のincident／債務なしを確認した同一transaction内で、購入コイン付与後に未付与残額を0へ精算し、アカウントholdを再計算する。未精算債務がある場合は許可しない。
- 管理者のRefund照合APIはStripe APIからRefund IDを再取得し、最新status・PaymentIntent・JPY通貨・金額・livemodeをサーバー側で検証してからincident詳細を更新・照合する。Webhook処理失敗時の`refund_reconciliation:` fallback incidentも、Stripe object IDがRefundでありSession identity／購入世代が一致する場合に限って同じ経路で確認できる。クライアントの確認フラグだけでは失敗Refundを照合できない。
- APIはPaymentIntent全体のRefund一覧を再取得し、Refundがすべて`failed`／`canceled`、Disputeが0件の場合だけ全額購入コインを一度だけ付与する。
- 成功済みRefund、処理中Refund、Dispute履歴、ID不一致は引き続き自動付与を拒否する。
- `status=paid`を既に返す注文でも、冪等キーに一致する`purchase_credit`台帳行が存在しない／内容不一致の場合は成功扱いせず、個別照合へ送る。
- 管理画面に失敗・取消Refund専用の照合導線を追加。これらをコイン回収ボタンへ誤誘導しない。

### C. Stripe Liveキーの開発環境使用を禁止

`src/lib/stripe.ts`でLive Stripe modeをVercel Production deploymentsに限定する。ローカル・開発・Preview・非Vercel環境にLive secret keyが誤設定されても決済APIを実行できないようにした。

### D. 購入停止時の既存Session失効スイープ

管理者がコイン購入をOFFにした際のpending Session走査を、最大500件ずつUUID keyset paginationで行うよう変更。走査上限（50,000件）に達して全件走査できない場合は、完了扱いにせず`unresolved=-1`で返す。各SessionはStripe APIで現在状態を取得し、openのみexpire、completeは決済完了として区別する。

## 4. 追加で確認した懸念と対策

| 項目 | 対策・現状 |
|---|---|
| Webhook偽造 | 署名とraw body検証、300秒timestamp tolerance |
| Webhook再送・同時実行 | event ID一意性、lease token、処理状態、冪等DB RPC |
| Webhook逆順 | Stripe `event.created`を比較し、同一秒の異なるeventは自動順序確定せず手動照合 |
| 金額改ざん | サーバー注文の金額・通貨・コイン数とStripe実額を照合 |
| ユーザー取り違え | LINE ID tokenと注文payerを基準に付与 |
| Session二重作成 | idempotency key、既存Session再利用、保存不能時の自動再作成停止 |
| 購入設定OFFとの競合 | purchase generation、DB advisory lock、Session expire |
| Test／Live混在 | Stripe key prefix、event livemode、Supabase project refの相互確認 |
| DB残高integer上限 | `paid_review`へ隔離し、付与済みと偽らない |
| Refund部分返金 | 成功済み累計額を使った比例計算とCEIL |
| Refund失敗・取消 | 返還対象外。paid_reviewの専用照合・再処理を追加 |
| Chargeback審査中 | hold継続、自動回収なし |
| Chargeback敗訴 | lost＋funds_withdrawnの両方を要求 |
| Chargeback勝訴 | won＋funds_reinstatedを要求。過去敗訴回収後の自動再付与は禁止 |
| 残高不足 | 利用可能残高だけ回収し、残額はコイン債務化 |
| hold解除の誤操作 | Stripe最新状態・incident・債務・未付与額を照合。業務ステータス変更だけでは解除不可 |
| DB function権限 | SECURITY DEFINER RPCのsearch_path固定、PUBLIC／anon／authenticatedのEXECUTE剥奪、service_role限定 |
| 管理者操作 | `requireAdmin`と操作メモ・冪等キー。外部債務精算は証憑記録後にStripe再照合 |
| ログへの秘密情報 | APIエラーは一般化し、秘密鍵・Webhook secret・LINE tokenをレスポンスに含めない |
| Stripe API障害 | Webhookは成功扱いにせず再送対象、必要時はholdをfail-closedで有効化 |
| Webhook処理時間 | 現行は署名検証後に同期処理する。特に`charge.refunded`の大量RefundページングはVercel実行時間・Checkout redirect待ち時間を超える可能性があるためTestで負荷確認し、必要なら永続キュー＋非同期workerへ移行 |
| Stripe APIバージョン | Event snapshotとREST APIはStripeアカウントのAPI versionに依存。Test endpointで実際のevent shape／API versionを確認し、将来のversion更新を管理 |
| 法令・表示 | 特商法の正式事業者情報、前払式支払手段該当性等の確認は別途必要 |

## 5. 修正対象の主なファイル

- `src/app/api/stripe/coin-purchase/route.ts`
- `src/app/api/stripe/coin-purchase/status/route.ts`
- `src/app/api/stripe/webhook/route.ts`
- `src/lib/stripe.ts`
- `src/app/api/admin/payment-settings/route.ts`
- `src/app/api/admin/stripe-incidents/orders/[orderId]/release-paid-review/route.ts`
- `src/app/api/admin/stripe-incidents/[id]/reconcile/route.ts`
- `.env.stripe-test.example`（Restricted Test API keyの最小権限例）
- `src/app/api/admin/stripe-orders/[id]/reconcile-wallet/route.ts`
- `src/app/api/admin/stripe-orders/[id]/settle-debt/route.ts`
- `src/app/api/admin/stripe-incidents/[id]/reconcile/route.ts`
- `.env.stripe-test.example`（Restricted Test API keyの最小権限例）
- `src/components/AdminPaymentSettingsPanel.tsx`
- `src/components/AdminCoinRefundLiabilitiesPanel.tsx`
- Stripe関連SQL `20261127_003`〜`20261127_012`

## 6. Migration候補

統合ZIP内のStripe差分migrationは次の順序。これは候補順であり、実DBのmigration ledger・関数定義・ACL・trigger・既存データを照合せずに一括適用してはならない。

1. `20261127_003_stripe_mode_and_checkout_kill_switch.sql`
2. `20261127_004_stripe_account_financial_hold.sql`
3. `20261127_005_stripe_paid_review_recovery.sql`
4. `20261127_006_coin_refund_overflow_guard.sql`
5. `20261127_007_stripe_refund_webhook_idempotency.sql`
6. `20261127_008_deferred_internal_coin_refunds.sql`
7. `20261127_009_stripe_refund_dispute_wallet_reconciliation.sql`
8. `20261127_010_cancellation_refund_pending_state.sql`
9. `20261127_011_stripe_refund_ordering_and_deferred_amount_semantics.sql`
10. `20261127_012_paid_review_failed_refund_recovery.sql`

前提migration（payment tables、global mutation gate、V48 refund lifecycle等）が対象DBに存在することを先にread-onlyで確認する。`docs/20261128_STRIPE_012_READ_ONLY_PREFLIGHT.sql`は012の関数定義・既存Refund incident状態を読むためのSQLであり、実行済みではない。`20261127_004`、`005`、`008`、`010`、`012`等は関数本文の厳密な文字列前提を持ち、live `pg_get_functiondef`が期待と異なる場合は停止する。

## 7. Stripe Testで必要な検証

以下は実施前チェックリストであり、本パッケージ作成時点では未実施。

- [ ] 専用Test Supabaseのproject refが本番refと異なること、接続先Vercel／LINEが本番データ・本番利用者へ接続しないことを確認。
- [ ] Stripe Sandbox/Test secret key、Webhook signing secret、Test modeを用意。Live keyは使用しない。
- [ ] Webhook endpointと上記イベント群をTest modeに登録。
- [ ] 通常購入：注文→Checkout→Webhook→1回だけコイン付与。
- [ ] 同一request key再送、同時Checkout要求、同一Webhook再送。
- [ ] Session ID保存失敗、Session期限切れ、決済中に購入OFF。
- [ ] paidイベントの逆順・同一秒イベント・Webhook lease期限切れ・Stripe API一時障害。
- [ ] 全額Refund、複数回部分Refund、Refund pending／failed／canceled。
- [ ] `paid_review`中のfailed／canceled Refund照合と再処理（過去にwallet照合で未付与残額が記録済みのケースも含む）。
- [ ] Dispute作成・審査中・lost/funds_withdrawn・won/funds_reinstated。
- [ ] 返金額＋Dispute額の合計、丸め、残高不足、コイン債務、外部精算後の再照合。
- [ ] 残高上限超過、未付与決済残額、管理者paid_review再処理。
- [ ] 金融hold中の通常コイン消費・応募・レッスン成立・購入付与が仕様どおり停止し、必要な完了処理は妨げないこと。
- [ ] 購入OFF時に全pending Sessionが失効またはcomplete／unresolvedとして正しく分類されること。
- [ ] Stripe modeとSupabase project refの不一致、Webhook livemode不一致を拒否すること。

## 8. 本番反映前の停止条件

- テスト環境で上記テストを完了し、結果を記録するまで本番購入を有効化しない。
- 実DBのmigration ledger、関数定義、制約、index、RLS、trigger、grantsを取得して差分migration適用順を確定するまでSQLを適用しない。
- Production project refとVercel Production envのStripe Live key／Webhook secret／app URLを相互確認するまで本番接続しない。
- 特商法の事業者情報プレースホルダーを正式情報に置き換え、前払式支払手段・資金決済法上の取扱いを確認するまで実決済を開始しない。
- GitHub Push、Vercel Deploy、Production SQL、Stripe設定変更、購入機能ONは別途明示承認を必要とする。

## 9. 公式仕様の参照先

- Stripe Checkout fulfillment：Webhookが支払後の確実なfulfillmentに必要で、同じSessionを複数回処理しても一度だけにすること。https://docs.stripe.com/checkout/fulfillment
- Stripe Webhooks：HTTPS endpoint、raw body＋`Stripe-Signature`＋`whsec_`の検証、イベント配信・再試行、処理時間の考慮。https://docs.stripe.com/webhooks
- Stripe Refund list：PaymentIntentでRefundを絞り込み、`starting_after`でページング可能。https://docs.stripe.com/api/refunds/list
- Stripe Dispute list：PaymentIntentでDisputeを絞り込み、`starting_after`でページング可能。https://docs.stripe.com/api/disputes/list

## 10. 未実施・限界

- Supabase OAuth／ChatGPT Supabaseプラグインは接続していない。組織全体にRead+Writeを要求する認可画面だったためキャンセル済み。
- Stripe ChatGPTプラグインも接続していない。Stripe SandboxのAPI／Webhook実地確認は未実施。
- Supabase SQL適用、Stripe API呼出し、実決済、Webhook配信、Vercel設定変更、GitHub Push、Deployは未実施。
- build／lint／test／typecheck／ローカルチェックはユーザー方針に従い未実施。
- 埋込Git HEAD `4da7f84`と現在の本番／テスト環境のソースが完全一致するかは未確認。
- 返金済み／未返金・債務・incidentの現行DB実データは接続せず、静的ソースのみで評価した。
- paid_review注文で成功済み部分RefundまたはDispute履歴がある場合は、全額自動付与せず、未付与残額の返金または個別履行を管理者対応する。部分的なpaid_review自動付与は今回の候補では行わない。

**最終判定：修正パッケージ候補完成。テスト環境検証・DB preflight・本番反映は未実施。Stripeコイン購入機能OFFを維持。**
