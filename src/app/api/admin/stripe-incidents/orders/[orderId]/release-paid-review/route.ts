import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";
import { assertStripeEventMode, stripeGet } from "@/lib/stripe";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
const noStore = { "Cache-Control": "no-store, no-cache, must-revalidate" };
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
type StripeObject = Record<string, unknown>;
type StripeList = StripeObject & { data?: StripeObject[]; has_more?: boolean };

function dbAdmin() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Supabase configuration missing");
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
}
function objectId(value: unknown): string | null {
  if (typeof value === "string") return value;
  if (value && typeof value === "object" && typeof (value as StripeObject).id === "string") return (value as StripeObject).id as string;
  return null;
}

async function listAll(resource: string, filters: Record<string, string>): Promise<StripeObject[]> {
  const all: StripeObject[] = [];
  let startingAfter: string | null = null;
  for (let page = 0; page < 100; page += 1) {
    const params = new URLSearchParams({ ...filters, limit: "100" });
    if (startingAfter) params.set("starting_after", startingAfter);
    const result = await stripeGet<StripeList>(`${resource}?${params.toString()}`);
    if (!Array.isArray(result.data) || typeof result.has_more !== "boolean") {
      throw new Error("Stripe list response is incomplete");
    }
    const batch = result.data;
    if (batch.some((item) => !item || typeof item.id !== "string" || !item.id.trim())) {
      throw new Error("Stripe list contains an object without a stable ID");
    }
    const seen = new Set(all.map((item) => item.id));
    if (batch.some((item) => seen.has(item.id!))) throw new Error("Stripe list contains duplicate object IDs");
    all.push(...batch);
    if (result.has_more !== true) return all;
    const lastId = objectId(batch[batch.length - 1]?.id);
    if (!lastId || lastId === startingAfter) throw new Error("Stripe list pagination did not advance");
    startingAfter = lastId;
  }
  throw new Error("Stripe list pagination exceeded the safety limit");
}

type RouteContext = { params: Promise<{ orderId: string }> };

export async function POST(request: NextRequest, context: RouteContext) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) return auth.response;
  try {
    const { orderId } = await context.params;
    if (!UUID_PATTERN.test(orderId)) return NextResponse.json({ error: "注文IDが不正です。" }, { status: 400, headers: noStore });
    const body = await request.json().catch(() => null) as { note?: unknown } | null;
    if (typeof body?.note !== "string" || body.note.trim().length < 1 || body.note.trim().length > 2000) {
      return NextResponse.json({ error: "再処理理由を入力してください。" }, { status: 400, headers: noStore });
    }
    const db = dbAdmin();
    const { data: order, error } = await db.from("payment_orders")
      .select("id,status,amount_jpy,currency,coin_amount,payer_user_id,coin_purchase_generation,stripe_checkout_session_id,stripe_payment_intent_id,stripe_dispute_id,stripe_dispute_status,stripe_disputed_amount_jpy")
      .eq("id", orderId).eq("payment_type", "coin_purchase").maybeSingle();
    if (error || !order) return NextResponse.json({ error: "購入注文が見つかりません。" }, { status: 404, headers: noStore });
    if (order.status !== "paid_review" || order.currency !== "jpy"
      || !Number.isSafeInteger(order.amount_jpy) || order.amount_jpy <= 0
      || !Number.isSafeInteger(order.coin_amount) || order.coin_amount <= 0
      || !Number.isSafeInteger(order.coin_purchase_generation) || order.coin_purchase_generation < 0
      || !order.payer_user_id || !order.stripe_checkout_session_id || !order.stripe_payment_intent_id) {
      return NextResponse.json({ error: "paid_reviewの再処理対象ではありません。" }, { status: 409, headers: noStore });
    }

    const session = await stripeGet<StripeObject>(`checkout/sessions/${encodeURIComponent(order.stripe_checkout_session_id)}`);
    assertStripeEventMode(session.livemode);
    const sessionPaymentIntent = objectId(session.payment_intent);
    const sessionMetadata = session.metadata && typeof session.metadata === "object" && !Array.isArray(session.metadata)
      ? session.metadata as Record<string, unknown> : {};
    if (session.id !== order.stripe_checkout_session_id || session.client_reference_id !== order.id
      || session.status !== "complete" || session.payment_status !== "paid" || sessionPaymentIntent !== order.stripe_payment_intent_id
      || Number(session.amount_total) !== order.amount_jpy || String(session.currency).toLowerCase() !== "jpy"
      || sessionMetadata.payment_type !== "coin_purchase" || sessionMetadata.payment_order_id !== order.id
      || sessionMetadata.payer_user_id !== order.payer_user_id
      || sessionMetadata.coin_amount !== String(order.coin_amount)
      || sessionMetadata.coin_purchase_generation !== String(order.coin_purchase_generation)) {
      return NextResponse.json({ error: "Stripe Checkout Sessionの現在状態が注文と一致しません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
    }

    const paymentIntent = await stripeGet<StripeObject>(`payment_intents/${encodeURIComponent(order.stripe_payment_intent_id)}`);
    assertStripeEventMode(paymentIntent.livemode);
    const paymentIntentMetadata = paymentIntent.metadata && typeof paymentIntent.metadata === "object" && !Array.isArray(paymentIntent.metadata)
      ? paymentIntent.metadata as Record<string, unknown> : {};
    if (paymentIntent.id !== order.stripe_payment_intent_id
      || paymentIntent.livemode !== (process.env.STRIPE_EXPECTED_MODE === "live")
      || paymentIntentMetadata.payment_type !== "coin_purchase"
      || paymentIntentMetadata.payment_order_id !== order.id
      || paymentIntentMetadata.payer_user_id !== order.payer_user_id
      || paymentIntentMetadata.coin_amount !== String(order.coin_amount)
      || paymentIntentMetadata.coin_purchase_generation !== String(order.coin_purchase_generation)
      || paymentIntent.status !== "succeeded"
      || Number(paymentIntent.amount) !== order.amount_jpy
      || Number(paymentIntent.amount_received) !== order.amount_jpy
      || String(paymentIntent.currency).toLowerCase() !== "jpy") {
      return NextResponse.json({ error: "Stripe PaymentIntentの現在状態が注文と一致しません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
    }
    const chargeId = objectId(paymentIntent.latest_charge);
    if (!chargeId) return NextResponse.json({ error: "Stripe Chargeを特定できないため自動再処理を停止しました。" }, { status: 409, headers: noStore });
    const charge = await stripeGet<StripeObject>(`charges/${encodeURIComponent(chargeId)}`);
    assertStripeEventMode(charge.livemode);
    if (objectId(charge.payment_intent) !== order.stripe_payment_intent_id
      || charge.livemode !== (process.env.STRIPE_EXPECTED_MODE === "live")
      || Number(charge.amount) !== order.amount_jpy
      || String(charge.currency).toLowerCase() !== "jpy") {
      return NextResponse.json({ error: "Stripe Chargeと購入注文の金額・通貨・モードが一致しません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
    }
    if (charge.refunded === true || Number(charge.amount_refunded ?? 0) > 0) {
      return NextResponse.json({ error: "返金または紛争の履歴があるため自動付与できません。個別の管理者対応が必要です。" }, { status: 409, headers: noStore });
    }
    // Query by PaymentIntent, not only latest_charge: a PaymentIntent can
    // have multiple Charge attempts. Any Refund and every Charge-linked Dispute
    // must be inspected before paid_review fulfillment.
    const [refunds, disputesByPaymentIntent, charges] = await Promise.all([
      listAll("refunds", { payment_intent: order.stripe_payment_intent_id }),
      listAll("disputes", { payment_intent: order.stripe_payment_intent_id }),
      listAll("charges", { payment_intent: order.stripe_payment_intent_id }),
    ]);
    const expectedLiveMode = process.env.STRIPE_EXPECTED_MODE === "live";
    const chargeIds = charges.map((item) => objectId(item.id)).filter((value): value is string => !!value);
    const mismatchedCharge = charges.length === 0 || charges.length > 25 || charges.some((item) => objectId(item.payment_intent) !== order.stripe_payment_intent_id
      || item.livemode !== expectedLiveMode || String(item.currency).toLowerCase() !== "jpy"
      || !Number.isSafeInteger(item.amount) || Number(item.amount) !== order.amount_jpy
      || typeof item.disputed !== "boolean") || !chargeIds.includes(chargeId);
    if (mismatchedCharge) {
      return NextResponse.json({ error: "PaymentIntentに紐づくCharge一覧を完全に検証できません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
    }
    const disputesByCharge: StripeObject[] = [];
    for (const id of chargeIds) {
      disputesByCharge.push(...await listAll("disputes", { charge: id }));
    }
    const disputesById = new Map<string, StripeObject>();
    for (const item of [...disputesByPaymentIntent, ...disputesByCharge]) {
      const disputeId = objectId(item.id);
      if (!disputeId) return NextResponse.json({ error: "Stripe DisputeのIDを確認できません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
      const existing = disputesById.get(disputeId);
      if (existing && (existing.status !== item.status || existing.amount !== item.amount
        || objectId(existing.charge) !== objectId(item.charge)
        || objectId(existing.payment_intent) !== objectId(item.payment_intent))) {
        return NextResponse.json({ error: "Stripeから同一Disputeの異なる状態が返りました。自動再処理を停止しました。" }, { status: 409, headers: noStore });
      }
      disputesById.set(disputeId, item);
    }
    const disputes = [...disputesById.values()];
    const mismatchedRefund = refunds.some((item) => {
      const paymentIntentId = objectId(item.payment_intent);
      const refundChargeId = objectId(item.charge);
      return paymentIntentId !== order.stripe_payment_intent_id || !refundChargeId || !chargeIds.includes(refundChargeId)
        || item.livemode !== expectedLiveMode
        || !Number.isSafeInteger(item.amount) || Number(item.amount) <= 0
        || String(item.currency).toLowerCase() !== "jpy";
    });
    const mismatchedDispute = disputes.some((item) => {
      const paymentIntentId = objectId(item.payment_intent);
      const disputeChargeId = objectId(item.charge);
      return (paymentIntentId !== null && paymentIntentId !== order.stripe_payment_intent_id)
        || !disputeChargeId || !chargeIds.includes(disputeChargeId)
        || item.livemode !== expectedLiveMode
        || String(item.currency).toLowerCase() !== "jpy"
        || !Number.isSafeInteger(item.amount) || Number(item.amount) <= 0
        || Number(item.amount) > order.amount_jpy;
    });
    if (mismatchedRefund || mismatchedDispute) {
      return NextResponse.json({ error: "Refund／DisputeとPaymentIntentの紐付けが一致しません。自動再処理を停止しました。" }, { status: 409, headers: noStore });
    }
    // A failed/canceled Refund did not return funds and therefore must not
    // prevent fulfillment forever. Any succeeded or nonterminal Refund remains
    // a hard stop; a Dispute is allowed only in the terminal no-funds state below.
    if (refunds.some((item) => !["failed", "canceled"].includes(String(item.status)))) {
      return NextResponse.json({ error: "成功済み・処理中のRefundがあるため自動付与できません。個別の管理者対応が必要です。" }, { status: 409, headers: noStore });
    }
    if ((charges.some((item) => item.disputed === true) && disputes.length === 0)
      || disputes.length > 1 || (disputes.length === 0 && order.stripe_dispute_id)) {
      return NextResponse.json({ error: "Dispute履歴の件数または注文側記録が一致しません。自動付与を停止しました。" }, { status: 409, headers: noStore });
    }
    if (disputes.length === 1) {
      const dispute = disputes[0];
      const disputeBalanceTransactions = dispute.balance_transactions;
      const noFundsTerminal = ["warning_closed", "prevented"].includes(String(dispute.status))
        && Array.isArray(disputeBalanceTransactions) && disputeBalanceTransactions.length === 0;
      const disputePaymentIntentId = objectId(dispute.payment_intent);
      const disputeChargeId = objectId(dispute.charge);
      if (dispute.id !== order.stripe_dispute_id || dispute.status !== order.stripe_dispute_status
        || (order.stripe_disputed_amount_jpy !== null && Number(order.stripe_disputed_amount_jpy) !== Number(dispute.amount))
        || (disputePaymentIntentId !== null && disputePaymentIntentId !== order.stripe_payment_intent_id)
        || !disputeChargeId || !chargeIds.includes(disputeChargeId)
        || dispute.livemode !== expectedLiveMode
        || String(dispute.currency).toLowerCase() !== "jpy"
        || !Number.isSafeInteger(dispute.amount) || Number(dispute.amount) <= 0
        || Number(dispute.amount) > order.amount_jpy || !noFundsTerminal) {
        return NextResponse.json({ error: "Disputeが資金移動なしで終了したことをStripe最新状態から確認できません。自動付与を停止しました。" }, { status: 409, headers: noStore });
      }
    }

    const { data, error: recoveryError } = await db.rpc("release_stripe_paid_review_order", {
      p_order_id: order.id, p_admin_line_user_id: auth.userId, p_note: body.note.trim(),
    });
    if (recoveryError || !data?.success) {
      return NextResponse.json({ error: data?.errorMessage || "paid_review注文を再処理できませんでした。" }, { status: 409, headers: noStore });
    }
    return NextResponse.json({ success: true, result: data }, { headers: noStore });
  } catch (error) {
    console.error("Stripe paid_review recovery error:", error instanceof Error ? error.name : "UNKNOWN");
    return NextResponse.json({ error: "Stripe決済の再照合に失敗しました。コイン付与は行っていません。" }, { status: 500, headers: noStore });
  }
}
