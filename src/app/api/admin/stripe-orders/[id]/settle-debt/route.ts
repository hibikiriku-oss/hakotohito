import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";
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
    if (!UUID_PATTERN.test(id)) return NextResponse.json({ error: "注文IDが不正です。" }, { status: 400, headers: noStore });
    const body = await request.json().catch(() => null) as { paidCoinAmount?: unknown; confirmedExternalSettlement?: unknown; note?: unknown; idempotencyKey?: unknown } | null;
    if (body?.confirmedExternalSettlement !== true || !Number.isSafeInteger(body.paidCoinAmount)
      || Number(body.paidCoinAmount) <= 0 || typeof body.note !== "string"
      || body.note.trim().length < 1 || body.note.trim().length > 2000
      || typeof body.idempotencyKey !== "string" || !/^[A-Za-z0-9:_-]{8,128}$/.test(body.idempotencyKey)) {
      return NextResponse.json({ error: "外部精算の確認、精算コイン数、管理者メモが必要です。" }, { status: 400, headers: noStore });
    }
    const { data, error } = await dbAdmin().rpc("settle_stripe_coin_order_debt", {
      p_order_id: id, p_admin_line_user_id: auth.userId,
      p_paid_coin_amount: Number(body.paidCoinAmount), p_note: body.note.trim(),
      p_idempotency_key: body.idempotencyKey,
    });
    if (error || !data?.success) return NextResponse.json({ error: data?.errorMessage || "債務精算を記録できませんでした。" }, { status: 409, headers: noStore });
    return NextResponse.json({ success: true, result: data,
      message: "債務精算を記録しました。Stripe最新状態を再照合するまで金融holdは解除されません。" }, { headers: noStore });
  } catch (error) {
    console.error("Stripe coin debt settlement error:", error instanceof Error ? error.name : "UNKNOWN");
    return NextResponse.json({ error: "債務精算を記録できませんでした。" }, { status: 500, headers: noStore });
  }
}
