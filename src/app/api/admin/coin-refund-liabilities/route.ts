import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
const noStore = { "Cache-Control": "no-store, no-cache, must-revalidate" };

function dbAdmin() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) throw new Error("Supabase configuration missing");
  return createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
}

export async function GET(request: NextRequest) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) return auth.response;
  try {
    const page = Math.max(1, Number(request.nextUrl.searchParams.get("page") || "1"));
    const pageSize = Math.min(100, Math.max(1, Number(request.nextUrl.searchParams.get("pageSize") || "25")));
    if (!Number.isSafeInteger(page) || page > 100000 || !Number.isSafeInteger(pageSize)) {
      return NextResponse.json({ error: "ページ指定が不正です。" }, { status: 400, headers: noStore });
    }
    const from = (page - 1) * pageSize;
    const { data, error, count } = await dbAdmin().from("coin_refund_liabilities")
      .select("id,source_transaction_id,user_id,amount,reason,status,created_at,settled_at,settled_by", { count: "exact" })
      .eq("status", "pending").order("created_at", { ascending: true })
      .range(from, from + pageSize - 1);
    if (error) throw error;
    return NextResponse.json({ success: true, items: data ?? [], total: count ?? 0, page, pageSize }, { headers: noStore });
  } catch (error) {
    console.error("Coin refund liabilities list error:", error instanceof Error ? error.name : "UNKNOWN");
    return NextResponse.json({ error: "返金待ち一覧を取得できませんでした。" }, { status: 500, headers: noStore });
  }
}
