# Hakotohito Stripe Wallet / Dispute / Webhook Audit Supplement 036

## 対象・前提
2026-11-28 advanced integrated Stripe packageを基準に、030〜035を統合した上で追加修正した差分です。2026-11-29 source ZIPおよびProductionと同一であることは未確認です。

## 監査範囲
- Stripe coin purchase / Checkout Session
- Stripe webhook signature / event claim / retry / event ordering
- Refund一覧・PaymentIntent identity・累計返金
- Dispute一覧・status・balance_transactions
- wallet clawback / debt / paid-review / financial hold
- Admin incident reconciliation / debt settlement UI and APIs

## 今回の追加修正
1. Wallet APIはRefund照合時も毎回Dispute一覧を取得し、PaymentIntent検索に加えてCharge単位でもDisputeを検索します。StripeのDispute.payment_intentがnullableでも取りこぼさず、Disputeが存在する注文を返金単独で照合してhold解除しないようにしました。035のWallet APIに `warning_closed` / `prevented` かつ `balance_transactions=[]` の場合だけ `dispute_no_funds` を追加。資金移動がない終了状態を、コイン回収0で安全に照合できるようにしました。審査中および未知の状態は従来どおり停止します。
2. Migration 015でwallet RPCに `dispute_no_funds` を追加。refund分の返還対象計算は維持し、過去に敗訴回収がある場合は自動処理を拒否します。paid_reviewのSQLゲートも、金融照合済みのDispute事故だけを通過させます。
3. AdminPaymentSettingsPanelにno-funds終了状態の照合操作を追加。paid_review再処理APIも、単一のwarning_closed/prevented DisputeがStripe最新状態で資金移動なしと確認できる場合だけ許可。
4. 034のMigration 014にあった未宣言 `v_fallback` を宣言・設定するよう修正。Webhook snapshotに金額・通貨がある場合、Stripe最新Refundと一致することもDB側で確認します。
5. Wallet APIのStripe一覧ページでdata配列・各ID・重複IDを厳格検証。Refund全件についてPaymentIntent、mode、JPY、金額、Charge IDを検証し、不正項目を黙って除外しません。
6. Migration 016で、購入世代番号の変更をCheckout復旧だけに適用。既存注文のRefund/Dispute復旧は、保存済みPaymentIntentの完全一致を必須としつつ、現行の購入世代変更だけを理由に拒否しないようにしました。
7. Migration 017で、外部債務精算の参照番号を注文単位ではなく全注文で一意化。同じ振込・決済参照番号を別注文に再利用して債務を二重に減らすことを防止します。
8. Migration 015では `last_action` / `action` のCHECK制約もno-funds専用値に拡張し、DB台帳とRPCのaction値が一致するようにしました。

## 統合内容
- 030/032/035: 複数Dispute停止、RefundのPaymentIntent個別照合、Stripe balance_transactions照合
- 031: incident保存後の後続注文状態更新失敗をWebhook再送で回復
- 033: 独立した金融holdの保持
- 034: 管理者Refund確認の原子的保存・identity guard（Migration 014の変数不具合修正を含む）
- 036: 上記の統合版Wallet API / Admin UI / Migrations 015〜017

## SQL適用順
基準パッケージのStripe migrations 003〜012を前提に、Migration 013 → 014 → 015 → 016 → 017の順です。013〜015は関数定義を検査してから置換するガードを含みます。016はWebhook復旧RPCを再定義し、017は既存の外部精算参照番号の重複を事前検査します。Migration 014はこのZIP内の修正版を使用してください。

## 検証と未実施事項
- TypeScript構文トランスパイル診断：対象5ファイルすべてエラー0件。ZIP整合性検査：OK。SQLの文字列・関数置換対象の静的照合も実施。
- PostgreSQL実行、SQL parser、Supabase適用、Next.js build、Stripe test/live event、Preview/Production、LINE実機確認は未実施。
- Stripe公式API仕様との照合は実施。実Stripeアカウントの状態やイベントは参照していません。
- 本番main、Supabase、Vercel、Stripe設定は一切変更していません。Stripeコイン購入は停止状態を維持してください。

## 注意
このZIPは差分ファイルをまとめた統合パッチです。完全なプロジェクトZIPではありません。適用前に基準プロジェクトの一致とmigration履歴を確認してください。
