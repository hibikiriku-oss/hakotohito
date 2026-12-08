# 管理者アカウントの施設種別切り替え：実装内容と適用順

## 目的

既存の管理者本人の演奏者アカウントを、同じ `users.id` / `line_user_id` のまま `facility` に切り替える。演奏者プロフィール、コイン残高、登録履歴、応募・マッチング・チャット等の既存データは削除・移行しない。

## 実装した変更

- `src/app/admin/coins/page.tsx`
  - 管理者メニューに「管理者自身を施設アカウントへ切り替え」操作を追加。
  - 実行前に保持データと切り替え内容を確認するダイアログを表示。
  - APIが進行中の項目を検出した場合、該当項目を表示して中止。
- `src/app/api/admin/account/switch-to-facility/route.ts`
  - `requireAdmin` でLINE IDトークンを検証。
  - Origin一致を必須化し、対象ユーザーIDはクライアントから受け取らない。
  - 管理者本人の検証済みLINE IDをRPCに渡す。
- `supabase/migrations/20261208_001_admin_switch_own_account_to_facility.sql`
  - グローバルmutation gateとユーザー行ロックの下で状態を確認。
  - 進行中マッチング、pending応募、未回答の送受信バンド招待、pendingレッスン申請および実施日が今日以降のmatchedレッスン、実施日が今日以降の公開中レッスン募集があれば変更せず停止。
  - バンドへの所属だけでは停止しない。進行中マッチングは `matches` の参加者情報で別途検出する。
  - 更新対象は `users.user_type` のみ。
- `supabase/migrations/20261208_002_match_chat_role_independent_auth.sql`
  - 本番から共有された現行RPC定義を基に、チャット権限を `user_type` 分岐から実際の参加者関係へ変更。
  - 施設側本人、または演奏者側本人（バンドの場合は従来どおり活動中リーダー）であれば許可。
  - LINE ID一致、activeアカウント、active match、対象マッチの参加者確認は維持。
- `src/app/facility/page.tsx`
  - 施設プロフィール未登録時は登録フォームを表示し、登録済みなら施設ホームへ遷移。

## DB適用順

1. `20261208_001_admin_switch_own_account_to_facility.sql`
2. `20261208_002_match_chat_role_independent_auth.sql`
3. その後にアプリをデプロイする。

APIだけを先にデプロイするとRPC未適用時に切り替えが失敗する。DB適用・デプロイはいずれも別途明示承認が必要。本パッケージ作成時点では本番DB・GitHub・Vercelには変更を加えていない。

## 切り替え後

- `/facility` で施設プロフィールの登録画面へ進む。
- `ADMIN_LINE_USER_ID` による管理者認証は `users.user_type` に依存しないため、管理者権限は維持される。
- 演奏者側のマッチチャットは実際の参加者確認で維持される。バンドチャットAPIも演奏者プロフィールとLINE IDを確認し、`user_type` では拒否しない。
- 演奏者ホーム等の通常画面は主種別 `facility` による制御を受ける。演奏者プロフィールと履歴の保持は、全ての演奏者向け機能を引き続き通常利用できることを意味しない。

## 検証上の制約

- ソース静的確認のみ。ローカルbuild/lint/typecheckは実施していない。
- 本番DBに対する読み書き、マイグレーション適用、API実行、GitHub push、Vercel deployは実施していない。
- 本番適用前に、両マイグレーションの前提列・関数・global mutation gateを本番DBで再確認する。
- デプロイ判定はユーザーの希望どおりVercel Production build結果を確認する。
