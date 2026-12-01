import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";
import { assertStripeEventMode, stripeGet } from "@/lib/stripe";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
const noStore = { "Cache-Control": "no-store, no-cache, must-revalidate" };
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function dbAdmin() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Supabase configuration missing");
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
}

type RouteContext = { params: Promise<{ id: string }> };

export async function POST(request: NextRequest, context: RouteContext) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) return auth.response;
  try {
    const { id } = await context.params;
    if (!UUID_PATTERN.test(id)) {
      return NextResponse.json({ error: "決済事故IDが不正です。" }, { status: 400, headers: noStore });
    }
    const body = await request.json().catch(() => null) as { note?: unknown; confirmedInStripe?: unknown } | null;
    if (body?.confirmedInStripe !== true || typeof body.note !== "string" || body.note.trim().length < 1 || body.note.trim().length > 2000) {
      return NextResponse.json({ error: "Stripe側の最新状態を確認した記録が必要です。" }, { status: 400, headers: noStore });
    }
    const db = dbAdmin();
    const { data: incident, error: incidentError } = await db.from("stripe_payment_incidents")
      .select("id,payment_order_id,incident_type,details,stripe_event_id,stripe_event_created")
      .eq("id", id).maybeSingle();
    if (incidentError || !incident) {
      return NextResponse.json({ error: "決済事故が見つかりません。" }, { status: 404, headers: noStore });
    }

    const incidentDetails = incident.details && typeof incident.details === "object" && !Array.isArray(incident.details)
      ? incident.details as Record<string, unknown> : {};
    const isDirectRefundIncident = incident.incident_type.startsWith("refund:");
    const isRefundFallbackIncident = incident.incident_type.startsWith("refund_reconciliation:");
    if (isDirectRefundIncident || isRefundFallbackIncident) {
      const refundId = isDirectRefundIncident
        ? incident.incident_type.slice("refund:".length)
        : typeof incidentDetails.stripe_object_id === "string" ? incidentDetails.stripe_object_id : "";
      if (!refundId.startsWith("re_")) {
        return NextResponse.json({ error: "Refund IDが不正です。" }, { status: 409, headers: noStore });
      }
      const { data: order, error: orderError } = await db.from("payment_orders")
        .select("id,stripe_payment_intent_id")
        .eq("id", incident.payment_order_id).eq("payment_type", "coin_purchase").maybeSingle();
      if (orderError || !order?.stripe_payment_intent_id) {
        return NextResponse.json({ error: "Refundに対応する購入注文を特定できません。" }, { status: 409, headers: noStore });
      }
      const refund = await stripeGet<Record<string, unknown>>(`refunds/${encodeURIComponent(refundId)}`);
      assertStripeEventMode(refund.livemode);
      const paymentIntent = typeof refund.payment_intent === "string"
        ? refund.payment_intent
        : refund.payment_intent && typeof refund.payment_intent === "object"
          && typeof (refund.payment_intent as Record<string, unknown>).id === "string"
          ? (refund.payment_intent as Record<string, unknown>).id as string
          : null;
      if (refund.id !== refundId || !["failed", "canceled"].includes(String(refund.status))
        || paymentIntent !== order.stripe_payment_intent_id
        || String(refund.currency).toLowerCase() !== "jpy"
        || typeof refund.amount !== "number" || !Number.isSafeInteger(refund.amount) || refund.amount <= 0) {
        return NextResponse.json({ error: "Stripe最新Refund状態が失敗・取消として注文と一致しません。holdを維持します。" }, { status: 409, headers: noStore });
      }
      if (isRefundFallbackIncident && (incidentDetails.session_identity_mismatch !== false
        || incidentDetails.purchase_generation_mismatch !== false
        || incidentDetails.actual_payment_intent_id !== order.stripe_payment_intent_id
        || incidentDetails.stripe_object_id !== refundId)) {
        return NextResponse.json({ error: "Refund incidentの購入注文・Session・購入世代のidentityが一致しません。個別照合が必要です。" }, { status: 409, headers: noStore });
      }
      if (typeof incident.stripe_event_id !== "string" || !Number.isSafeInteger(incident.stripe_event_created)) {
        return NextResponse.json({ error: "Stripeイベントの順序情報が不足しています。個別照合が必要です。" }, { status: 409, headers: noStore });
      }
      const { data: verified, error: verifyError } = await db.rpc("record_stripe_refund_verification", {
        p_incident_id: id,
        p_expected_stripe_event_id: incident.stripe_event_id,
        p_expected_stripe_event_created: incident.stripe_event_created,
        p_refund_id: refundId,
        p_payment_intent_id: order.stripe_payment_intent_id,
        p_refund_status: refund.status,
        p_refund_amount: refund.amount,
        p_currency: String(refund.currency).toLowerCase(),
      });
      if (verifyError || !verified?.success) {
        return NextResponse.json({ error: verified?.errorMessage || "最新Refund状態の原子的な保存に失敗しました。holdを維持します。" }, { status: 409, headers: noStore });
      }
    }

    const { data, error } = await db.rpc("reconcile_stripe_payment_incident_financially", {
      p_incident_id: id,
      p_admin_line_user_id: auth.userId,
      p_note: body.note.trim(),
      p_confirmed_in_stripe: true,
    });
    if (error || !data?.success) {
      return NextResponse.json({ error: data?.errorMessage || "金融holdの照合記録を保存できませんでした。" }, { status: 409, headers: noStore });
    }
    return NextResponse.json({ success: true, result: data }, { headers: noStore });
  } catch (error) {
    console.error("Stripe financial reconciliation error:", error instanceof Error ? error.name : "UNKNOWN");
    return NextResponse.json({ error: "金融holdの照合記録を保存できませんでした。" }, { status: 500, headers: noStore });
  }
}
