# 2026-11-27 Stripe／返金ライフサイクル追加静的監査

## 対象
統合プロジェクト候補 `Hakotohito_Integrated_Full_Project_Stripe_Remediation_20261127` のStripe購入・Webhook・返金／Dispute照合・内部コイン返金migrationとAPI。

## 確認して修正した事項

### 1. 内部コイン返金の返金済み額／返金待ち額の混同
`refund_coin_transaction(uuid,text)` の残高上限超過分岐は、残高へ加算していないにもかかわらず `refundAmount=v_amount` を返していた。呼び出し側の一部はこの値を実際の返金済み額として累積するため、ユーザー表示・退会結果等で返金済みと誤認させる可能性がある。

対応：`20261127_011_stripe_refund_ordering_and_deferred_amount_semantics.sql` で、該当分岐を `refundAmount=0`、`refundPendingAmount=v_amount` に変更。返金額がinteger台帳の表現上限を超える異常値は、保存不能なliabilityへcastせず明示的にfail closed。

### 2. Stripe返金Webhookの注文ステータス巻き戻り
Webhook incident自体はevent.createdを比較していたが、`payment_orders.stripe_refund_amount_jpy` とstatusの更新は直接UPDATEで、古いイベントの到着による巻き戻りを防いでいなかった。

対応：同migrationで `stripe_refund_last_event_id` と `apply_stripe_coin_order_refund_event(...)` を追加。注文行をロックし、event.createdが古い場合は無視、同じevent IDは冪等、同一秒の別event IDは順序不明として拒否する。Webhook sourceをこのRPC呼び出しへ変更。

## 未解消・外部検証が必要な事項

1. Production Vercel commit `5074112` と統合元V48 HEAD `4da7f84` の完全同一性は未証明。
2. Production Supabase migration history、関数定義、trigger、RLS、ACLのread-only再照合は未実施。
3. Migration `20261127_003`〜`011` は候補。実DBへの適用は未実施。特に既存関数本文の文字列置換migrationは、対象DBの `pg_get_functiondef` が期待契約と一致することを専用Test DBで事前確認する必要がある。
4. Stripe TestのCheckout、Webhook再送／逆順／同一秒、部分・全額返金、返金失敗、Dispute created/updated/closed/funds_withdrawn/funds_reinstated、paid_review回復は未実施。
5. StripeのDispute一覧・複数Dispute、複数Chargeを持つPaymentIntent、複数Refundを跨ぐ累計額の実環境照合は未実施。
6. 全キャンセル経路（個別match、イベント／レンタル全体、lesson、直接依頼拒否、退会）の実DBでのrefundPending伝播・Outbox通知文言確認は未実施。
7. コイン購入機能はOFFを維持。Stripe TestキーをProduction Supabaseへ接続しない。

## 実施していないこと

- build／lint／test／typecheck／ローカルチェック
- Supabase SQL適用・本番DB変更
- Stripe API設定変更・実決済
- GitHub Push・Vercel Deploy

## 判定
今回の修正は静的ソース監査で発見した2件への候補修正。**すべての不具合解消・本番リリース可能とは判定しない。** PostgreSQLとStripeの専用Test環境での実証、Production DBとの差分照合が残る。
