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
    const params = new URL(request.url).searchParams;
    const page = Number(params.get("page") ?? "1");
    const pageSize = Number(params.get("pageSize") ?? "25");
    if (!Number.isSafeInteger(page) || page < 1 || !Number.isSafeInteger(pageSize) || pageSize < 1 || pageSize > 100) {
      return NextResponse.json({ error: "ページ指定が不正です。" }, { status: 400, headers: noStore });
    }
    const from = (page - 1) * pageSize;
    const to = from + pageSize - 1;
    const { data, error, count } = await dbAdmin().from("stripe_webhook_events")
      .select("id,stripe_event_id,event_type,processing_status,error_message,received_at,processed_at,attempt_count,livemode,api_version,payment_type,payment_order_id,ignored_reason_code", { count: "exact" })
      .in("processing_status", ["failed", "ignored"])
      .order("received_at", { ascending: false }).range(from, to);
    if (error) return NextResponse.json({ error: "Webhook確認一覧を取得できませんでした。" }, { status: 500, headers: noStore });
    return NextResponse.json({ events: data ?? [], page, pageSize, total: count ?? 0, hasMore: from + (data?.length ?? 0) < (count ?? 0) }, { headers: noStore });
  } catch {
    return NextResponse.json({ error: "Webhook確認一覧を取得できませんでした。" }, { status: 500, headers: noStore });
  }
}
