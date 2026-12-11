# 2026-12-11 ZIP 退会機能レビュー結果

## 確認した不一致
1. 退会RPCが成立済みマッチングを自動キャンセルしていた。
2. 退会RPCが未成立直接依頼を自動拒否し、必要に応じて返金していた。
3. 退会RPCが通常応募・バンド応募・レッスン応募・レッスン募集・施設募集を自動終了していた。
4. 退会RPCが未回答のバンド招待を自動取消していた。
5. プロフィール画面が「進行中の演奏マッチングはキャンセルされます」と誤案内していた。
6. Productionの読み取り結果で `cancel_match_with_notification_outbox(uuid,uuid,uuid,text)` が欠落していることを確認済み。施設側・演奏者側のキャンセルAPIはこのRPCを呼ぶため、通常の事前キャンセルが失敗する構成だった。

## 修正方針
- 共有advisory lock `(2147483000, 20261116)` の下で、退会対象に未処理項目があるかを先に確認。
- 未処理があれば、取引データを変更せず退会を拒否。
- 通常機能で本人が終了した後だけ、既存退会ライフサイクルを実行。
- 既存のバンドリーダー引継ぎ／解散処理は維持し、新しいバンド仕様は追加しない。
- 返金RPCの冪等性・source_transaction_id連携は変更しない。
- 返金負債テーブル等の新規テーブルは追加しない。

## 適用前の確認事項
- `withdraw_user_account(text)` と `withdraw_user_account_with_notification_outbox(text)` の所有者・SECURITY DEFINERが想定どおりであること。
- 対象テーブルのglobal mutation gateが有効であること。
- `reject_direct_invitation_with_refund(uuid,uuid)` が存在すること。
- `line_notification_outbox` の既存トリガー・制約がZIP記載の前提と一致すること。
- ライブイベントテーブルが存在する場合、実際の外部キー列が `live_event_id` または `event_id` であること。

## 未実施
- 本番DBへのSQL実行、Vercelデプロイ、LINE実機テスト。
- ローカルbuild/lint/test/typecheck。
