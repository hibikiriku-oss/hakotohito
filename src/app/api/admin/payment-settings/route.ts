import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";
import { isStripeConfigurationReady, stripeGet, stripeRequest } from "@/lib/stripe";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
const noStore = { "Cache-Control": "no-store, no-cache, must-revalidate" };
function dbAdmin() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Supabase configuration missing");
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
}
function stripeConfigured() {
  return isStripeConfigurationReady();
}

async function expirePendingCoinPurchaseSessions() {
  const db = dbAdmin();
  const orders: Array<{ id: string; stripe_checkout_session_id: string | null }> = [];
  const pageSize = 500;
  let completeScan = false;
  let lastId: string | null = null;
  for (let page = 0; page < 100; page += 1) {
    let query = db.from("payment_orders")
      .select("id,stripe_checkout_session_id")
      .eq("payment_type", "coin_purchase").eq("status", "pending")
      .order("id", { ascending: true }).limit(pageSize);
    if (lastId) query = query.gt("id", lastId);
    const { data, error } = await query;
    if (error) return { attempted: 0, expired: 0, completed: 0, unresolved: -2 };
    const batch = data ?? [];
    orders.push(...batch);
    if (batch.length < pageSize) { completeScan = true; break; }
    lastId = batch[batch.length - 1].id;
  }
  // Do not claim a complete kill-switch sweep if the bounded scan was exhausted.
  if (!completeScan) return { attempted: 0, expired: 0, completed: 0, unresolved: -2 };
  let attempted = 0;
  let expired = 0;
  let completed = 0;
  let unresolved = 0;
  for (const order of orders) {
    if (!order.stripe_checkout_session_id) { unresolved += 1; continue; }
    attempted += 1;
    try {
      const session = await stripeGet<Record<string, unknown>>(
        `checkout/sessions/${encodeURIComponent(order.stripe_checkout_session_id)}`,
      );
      if (session.status === "complete") { completed += 1; continue; }
      if (session.status === "open") {
        const result = await stripeRequest<Record<string, unknown>>(
          `checkout/sessions/${encodeURIComponent(order.stripe_checkout_session_id)}/expire`, new URLSearchParams(),
        );
        if (result.status !== "expired") { unresolved += 1; continue; }
      } else if (session.status !== "expired") {
        unresolved += 1;
        continue;
      }
      const { data: updated, error: updateError } = await db.from("payment_orders")
        .update({ status: "cancelled", updated_at: new Date().toISOString() })
        .eq("id", order.id).eq("status", "pending")
        .eq("stripe_checkout_session_id", order.stripe_checkout_session_id)
        .select("id").maybeSingle();
      if (updateError || !updated) unresolved += 1;
      else expired += 1;
    } catch {
      unresolved += 1;
    }
  }
  return { attempted, expired, completed, unresolved };
}

export async function GET(request: NextRequest) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) return auth.response;
  try {
    const { data, error } = await dbAdmin().from("payment_feature_settings")
      .select("coin_purchase_enabled,monthly_coin_purchase_limit_jpy").eq("id", 1).single();
    if (error || !data) return NextResponse.json({ error: "決済設定を取得できませんでした。" }, { status: 500, headers: noStore });
    return NextResponse.json({ settings: { coin_purchase_enabled: data.coin_purchase_enabled === true, monthly_coin_purchase_limit_jpy: Number(data.monthly_coin_purchase_limit_jpy ?? 5000) }, stripeConfigured: stripeConfigured() }, { headers: noStore });
  } catch {
    return NextResponse.json({ error: "決済設定を取得できませんでした。" }, { status: 500, headers: noStore });
  }
}

export async function PUT(request: NextRequest) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) return auth.response;
  try {
    const body = await request.json().catch(() => null) as Record<string, unknown> | null;
    if (!body || Array.isArray(body)) {
      return NextResponse.json({ error: "設定内容が正しくありません。" }, { status: 400, headers: noStore });
    }
    const keys = Object.keys(body);
    const hasEnabled = Object.prototype.hasOwnProperty.call(body, "coin_purchase_enabled");
    const hasLimit = Object.prototype.hasOwnProperty.call(body, "monthly_coin_purchase_limit_jpy");
    if (keys.some((key) => !["coin_purchase_enabled", "monthly_coin_purchase_limit_jpy"].includes(key))
      || (!hasEnabled && !hasLimit)
      || (hasEnabled && typeof body.coin_purchase_enabled !== "boolean")
      || (hasLimit && (!Number.isSafeInteger(body.monthly_coin_purchase_limit_jpy)
        || Number(body.monthly_coin_purchase_limit_jpy) < 1 || Number(body.monthly_coin_purchase_limit_jpy) > 10000000))) {
      return NextResponse.json({ error: "月間購入上限は1〜10,000,000円の整数で指定してください。" }, { status: 400, headers: noStore });
    }
    if (hasEnabled && body.coin_purchase_enabled && !stripeConfigured()) {
      return NextResponse.json({ error: "Stripe環境変数が不足しているため有効化できません。" }, { status: 400, headers: noStore });
    }
    const db = dbAdmin();
    if (hasLimit) {
      const { error: limitError } = await db.from("payment_feature_settings")
        .update({ monthly_coin_purchase_limit_jpy: Number(body.monthly_coin_purchase_limit_jpy), updated_at: new Date().toISOString() })
        .eq("id", 1);
      if (limitError) return NextResponse.json({ error: "月間購入上限を保存できませんでした。" }, { status: 500, headers: noStore });
    }
    let generation: number | null = null;
    if (hasEnabled) {
      const { data, error } = await db.rpc("set_coin_purchase_enabled", {
        p_enabled: body.coin_purchase_enabled, p_admin_line_user_id: auth.userId,
      });
      if (error || !Number.isSafeInteger(Number(data))) {
        return NextResponse.json({ error: "決済設定を保存できませんでした。月間上限の変更が先に保存されている場合があります。" }, { status: 500, headers: noStore });
      }
      generation = Number(data);
    }
    const sessionCleanup = hasEnabled && body.coin_purchase_enabled === false && stripeConfigured()
      ? await expirePendingCoinPurchaseSessions()
      : hasEnabled && body.coin_purchase_enabled === false
        ? { attempted: 0, expired: 0, completed: 0, unresolved: -1 }
        : null;
    const { data: saved, error: savedError } = await db.from("payment_feature_settings")
      .select("coin_purchase_enabled,monthly_coin_purchase_limit_jpy,coin_purchase_generation").eq("id", 1).single();
    if (savedError || !saved) return NextResponse.json({ error: "保存後の設定を確認できませんでした。" }, { status: 500, headers: noStore });
    return NextResponse.json({
      success: true,
      settings: { coin_purchase_enabled: saved.coin_purchase_enabled === true, monthly_coin_purchase_limit_jpy: Number(saved.monthly_coin_purchase_limit_jpy), coin_purchase_generation: Number(saved.coin_purchase_generation ?? generation ?? 0) },
      ...(sessionCleanup ? { sessionCleanup } : {}),
    }, { headers: noStore });
  } catch {
    return NextResponse.json({ error: "決済設定を保存できませんでした。" }, { status: 500, headers: noStore });
  }
}
