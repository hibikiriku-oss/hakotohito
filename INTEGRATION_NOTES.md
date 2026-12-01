# Hakotohito 037 統合パッチ（作業版）

基準：Hakotohito_Integrated_Full_Project_20261130_037.zip

## 統合内容
- 月5,000円を初期値とする、日本時間の暦月購入上限を追加。管理画面から1〜10,000,000円に変更可能。
- 月間上限はDBの単一トランザクションRPCで判定し、注文作成と同時に確定。pending・paid・paid_review・partially_refunded・refundedを集計し、failed/cancelledは除外。
- 037既存のLINE認証、financial hold、購入generation照合、Stripe Session失効・再開、Session attach、1回315,000円上限、1ユーザー1件pendingルールを維持。RPCはgenerationをDB内で再確認。
- 037の管理画面にある返金債務・Webhook・incident・wallet管理機能を維持し、月間上限設定だけを追加。
- 募集条件（初心者を謝礼あり案件から除外）、セッション応募期限、キャンセル返金保留表示、レッスン返金snapshot fail-closedの修正を含む。

## 未実施・重要
- Supabase SQLは未適用。既存Migration履歴・DB関数定義・必要列を実DBで確認してから適用すること。
- Vercel Preview/Production build、Stripeテスト、LINE実機確認は未実施。
- mainへのcommit/push/deployは未実施。
- 月間購入額の表示は注文作成月(created_at)を基準とする。注文を月跨ぎで再開する場合の扱いは運用確認が必要。
- このZIPは037への差分パッチ。037のルートへ展開する前にバックアップを取り、Vercel PreviewのBuild結果を確認すること。
