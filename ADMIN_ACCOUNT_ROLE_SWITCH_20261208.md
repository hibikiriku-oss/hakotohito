# 管理者アカウントの施設種別切り替え（2026-12-08）

## 目的

`ADMIN_LINE_USER_ID` に対応する既存の演奏者アカウントについて、同じ `users.id` のまま主種別を `facility` に切り替える。演奏者プロフィール、LINE ID、コイン残高、マッチング・取引・メッセージ等の履歴は削除・移行しない。

## 実装

- `POST /api/admin/account/switch-to-facility`
  - LINE IDトークンを `requireAdmin` で検証
  - Origin一致を必須化
  - 対象ユーザーIDをリクエスト本文から受け取らず、検証済み管理者LINE IDでDB側が特定
  - no-store応答
- `admin_switch_own_account_to_facility(text)` RPC
  - `service_role` のみ実行可能
  - グローバル mutation gate とユーザー行ロックの下で検査・更新
  - `users.user_type` のみ `performer` から `facility` に変更
  - 進行中マッチング、pending/accepted応募、送受信いずれかの未回答バンド招待、未処理／成立済みレッスン、公開中レッスン募集があれば変更せず停止。バンド所属だけでは停止しない
  - `facilities` プロフィールは施設情報が未入力のため自動生成しない。切り替え後に通常の施設プロフィール画面で登録する
- `get_match_chat_page_atomic` / `send_match_chat_message_atomic` は実際の参加者関係で認可し、主種別変更後も演奏者側の本人アクセスを維持する

## 保持される情報

- `users.id` と `line_user_id`
- コイン残高、登録履歴、プロフィール表示名等
- `performers` 行と演奏者としての過去履歴
- マッチング、応募、チャット、決済・コイン取引の履歴

## 適用前の注意

- このマイグレーションは候補ソースであり、まだ本番DBへ適用していない。
- 本番適用前に、現在の本番DBで `20261208_001` の依存テーブル・列・global mutation gate の存在を確認する。
- マイグレーション適用後、管理者本人のLINEで専用APIを実行し、施設プロフィールを登録する。
- APIソースだけを先行デプロイするとRPC未適用時に失敗する。DBマイグレーションの適用順とVercelビルド結果を確認してからリリースする。
- ローカルbuild/lint/typecheckをデプロイ判定ゲートにはしない。VercelのProduction build結果を確認する。
