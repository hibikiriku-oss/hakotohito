# MMatch 2026-12-11 source ZIP 修正パッケージ

## 目的
既存合意済みの退会方針に合わせ、退会前に本人が未処理の応募・募集・マッチング・直接依頼・レッスン・ライブイベント等を通常機能で終了するまで退会を拒否します。退会RPC内でそれらを自動キャンセル・拒否・返金しません。

## 変更内容
- `supabase/migrations/20261212_001_enforce_prewithdrawal_clearance.sql`
  - 共有advisory lockの下で退会前チェックを追加。
  - 未処理項目がある場合はデータを変更せず退会を拒否し、画面に理由を表示。
  - 既存の退会ライフサイクル関数は、事前チェック通過後のみ内部実行可能にする。
  - 既存のバンドリーダー引継ぎ／解散処理は維持。
  - Productionの読み取り結果で欠落確認済みのマッチングキャンセル通知RPCを復元。
  - 通常の直接依頼辞退・返金・施設通知RPCも復元し、source-linked refundを正しく判定。
- `src/app/api/account/withdraw/route.ts`
  - 退会ブロック理由を安全な日本語メッセージとして表示。
- `src/app/performer/profile/edit/page.tsx` / `src/app/facility/profile/edit/page.tsx`
  - 「退会時に自動キャンセルされる」という誤案内を修正。
- `WITHDRAWAL_REVIEW_REPORT_20261212.md`
  - 確認結果と適用時の注意を記載。

## 適用順
1. 本番Supabaseのバックアップと現行関数定義を保全。
2. SQL Editorで `supabase/migrations/20261212_001_enforce_prewithdrawal_clearance.sql` を一括実行。
3. SQL成功後に、このZIPのアプリソースをmainへ反映。
4. Vercel Production BuildがReadyであることを確認してからProductionへ反映。
5. テストユーザーで、未処理項目がある場合に退会が拒否され、マッチング・応募・残高・返金・通知が変更されないことを確認。
6. 通常機能で未処理項目を本人が解消した後だけ退会できること、通常キャンセルの返金・通知が一度だけ確定することを確認。

## 適用上の注意
- 本番DBへのSQL実行・Vercelデプロイは行っていません。
- SQLはProductionの現行スキーマと関数所有者・権限を適用直前に照合してください。前提不一致時はmigration preflightが停止します。
- ローカルbuild/lint/test/typecheckは実施していません。
- ライブイベントテーブルが存在する場合、列名を確認して主催中・参加確定中の状態もチェックします。
