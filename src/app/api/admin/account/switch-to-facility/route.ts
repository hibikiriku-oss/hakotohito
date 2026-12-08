import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
  Vary: "Authorization, Origin",
};

function jsonResponse(body: Record<string, unknown>, status = 200) {
  return NextResponse.json(body, { status, headers: NO_STORE_HEADERS });
}

function isSameOriginRequest(request: NextRequest): boolean {
  const origin = request.headers.get("origin");
  if (!origin) return false;
  try {
    return new URL(origin).origin === new URL(request.url).origin;
  } catch {
    return false;
  }
}

export async function POST(request: NextRequest) {
  if (!isSameOriginRequest(request)) {
    return jsonResponse({ error: "不正なリクエストです" }, 403);
  }

  const auth = await requireAdmin(request);
  if (!auth.authorized) {
    Object.entries(NO_STORE_HEADERS).forEach(([key, value]) => {
      auth.response.headers.set(key, value);
    });
    return auth.response;
  }

  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!supabaseUrl || !serviceRoleKey) {
    console.error("Admin role switch: Supabase configuration is missing.");
    return jsonResponse({ error: "アカウント切り替えを実行できません" }, 500);
  }

  const supabase = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const { data, error } = await supabase.rpc(
    "admin_switch_own_account_to_facility",
    { p_line_user_id: auth.userId }
  );

  if (error) {
    console.error("Admin role switch RPC failed", { code: error.code });
    return jsonResponse({ error: "切り替え処理に失敗しました。DBマイグレーションの適用状態を確認してください" }, 500);
  }

  if (!data || typeof data !== "object" || Array.isArray(data)) {
    return jsonResponse({ error: "切り替え結果を確認できませんでした" }, 500);
  }

  const result = data as Record<string, unknown>;
  if (result.success !== true) {
    return jsonResponse(result, result.blocked === true ? 409 : 400);
  }

  return jsonResponse({
    success: true,
    alreadyFacility: result.alreadyFacility === true,
    message: result.message,
    redirectTo: "/facility",
  });
}
