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
    if (!UUID_PATTERN.test(id)) return NextResponse.json({ error: "返金債務IDが不正です。" }, { status: 400, headers: noStore });
    const body = await request.json().catch(() => null) as { note?: unknown } | null;
    if (typeof body?.note !== "string" || body.note.trim().length < 1 || body.note.trim().length > 2000) {
      return NextResponse.json({ error: "精算メモが必要です。" }, { status: 400, headers: noStore });
    }
    const { data, error } = await dbAdmin().rpc("settle_coin_refund_liability", {
      p_liability_id: id, p_actor: auth.userId, p_note: body.note.trim(),
    });
    if (error || !data?.success) return NextResponse.json({ error: data?.errorMessage || "返金債務を精算できませんでした。" }, { status: 409, headers: noStore });
    return NextResponse.json({ success: true, result: data }, { headers: noStore });
  } catch (error) {
    console.error("Coin refund liability settlement error:", error instanceof Error ? error.name : "UNKNOWN");
    return NextResponse.json({ error: "返金債務を精算できませんでした。" }, { status: 500, headers: noStore });
  }
}
