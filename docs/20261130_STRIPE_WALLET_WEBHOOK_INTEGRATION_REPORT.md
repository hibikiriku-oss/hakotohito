# Stripe Wallet / Dispute / Webhook 統合監査 036

## 統合基準
- Stripe統合コード・SQL・ルート構成: `Hakotohito_Integrated_Full_Project_Stripe_Remediation_20261127`（2026-11-28 advanced package）
- アプリケーションソース差分: `src_20261129_1723.zip`（2026-11-29 source snapshot）を `src/` 全体へ反映
- 11/29 source ZIPには `src/` のみが含まれていたため、package.json / lockfile / Next.js設定などルート構成は11/28 advanced package由来。実リポジトリのルート構成との一致は未確認。

## 11/29ソースとの整合
11/29ソースの通常アプリAPI・画面・コンポーネントは原則保持し、Stripe統合に必要な以下だけをadvanced packageの実装へ置換・統合した。
- Stripe webhook / coin purchase API / Stripe mode helper
- Admin payment settings / incident list / payment settings panel
- Stripe incidents / wallet / debt / paid-review / webhook event 管理API
- refund liability panel

LINE認証は11/29の `verifyLineBearerToken`（ID tokenとaccess tokenの両方を検証）を保持。購入画面・購入完了画面・status APIのaccess-tokenフローを維持し、advanced coin-purchase APIも `verifyLineBearerToken` を使用するよう調整した。購入画面には `expectedYenPerCoin` を追加し、financial hold理由を表示する。

また、11/29 source snapshotに残っていた以下の既知の識別子ミスを修正した。
- `/api/favorites`: 未定義 `idToken` 参照とifブロック不整合を修正
- `/api/performer/matches`: 未定義 `idToken` 参照を `token` に修正
- performer favorites画面の削除操作: 未定義 `idToken` 参照を `accessToken` に修正

## Stripe監査・修正
1. Wallet APIはPaymentIntentに紐づくCharge一覧、Refund一覧、Dispute一覧を取得。DisputeはPaymentIntent検索に加え、Charge単位でも検索し、`Dispute.payment_intent` がnullableの場合もChargeの所属で照合する。
2. Refund全件のID・PaymentIntent・Charge・mode・JPY・金額を検証。ページング欠落、ID欠落、重複ID、処理中Refundは自動照合を停止。
3. Refund単独の照合でもDispute一覧を必ず確認。Disputeが存在する注文は返金だけでhold解除しない。
4. Disputeは複数件なら自動照合を停止。lost/wonはBalance Transactionの符号・金額・通貨・IDを確認。warning_closed/preventedはBalance Transactionが空の場合だけno-fundsとして扱う。
5. paid_reviewの再処理は、Refund全件とCharge/Dispute全件を確認し、no-funds terminal Dispute以外は停止。
6. WebhookはイベントIDのclaim、イベント順序、再送、incident保存後の後続処理失敗を考慮。PaymentIntentのメタデータ解決がnullでもDBのPaymentIntent一致で復旧hold先を検索。
7. 返金・Disputeの復旧holdでは、現行購入世代の変更だけを理由に過去注文を拒否しない。Refund/Disputeは既存PaymentIntent完全一致を必須とし、Checkout復旧は従来どおり購入世代を確認。
8. 外部債務精算参照番号を全注文で一意化し、同じ振込参照番号を別注文へ再利用した二重精算を防止。
9. 独立した金融holdをStripe照合で解除しない。no-funds Disputeのaction値・CHECK制約・paid_review gateを整合。

## SQL適用順
基準パッケージのStripe migrations 001〜012を前提に、次の順序。
1. `20261127_013_preserve_independent_financial_holds.sql`
2. `20261127_014_atomic_refund_verification_and_identity_guard.sql`
3. `20261127_015_terminal_no_funds_dispute_reconciliation.sql`
4. `20261127_016_scope_purchase_generation_guard.sql`
5. `20261127_017_global_external_settlement_idempotency.sql`

Migration 014は未宣言変数を修正済み。Migration 015はwallet RPCとCHECK制約を同時に拡張。Migration 016はWebhook復旧holdの世代判定を分離。Migration 017は既存の外部精算参照番号重複を検出してからグローバル一意indexを作成する。

## 検証状況
- TypeScript/TSX構文トランスパイル診断: merged `src/` 153ファイル、構文エラー0件。
- SQL dollar-quote delimiter と置換アンカーの静的確認: OK。
- ZIP整合性: 作成時に確認。
- 未実施: Next.js build、型チェック、PostgreSQL実行/SQL parser、Supabase適用、Stripe test/live API・Webhook実イベント、Vercel Preview/Production、LINE実機確認。

## 反映上の注意
これは統合候補であり、デプロイ済みではない。Production / main / Supabaseは変更していない。Stripeコイン購入は停止状態を維持すること。実リポジトリのpackage.json/lockfileと11/29 source以後の変更を比較し、Vercel build結果とSQL適用前検査を確認してから反映する。
