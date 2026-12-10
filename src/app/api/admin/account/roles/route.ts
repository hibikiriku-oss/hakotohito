import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { requireAdmin } from "@/lib/admin-auth";
import { readAdminRoleCookie } from "@/lib/admin-role-context";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
  Vary: "Authorization, Origin, Cookie",
};

function json(body: Record<string, unknown>, status = 200) {
  return NextResponse.json(body, { status, headers: HEADERS });
}

function sameOrigin(request: NextRequest) {
  const origin = request.headers.get("origin");
  if (!origin) return false;
  try {
    return new URL(origin).origin === new URL(request.url).origin;
  } catch {
    return false;
  }
}

function getServiceClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) return null;
  return createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
}

async function authorize(request: NextRequest) {
  const auth = await requireAdmin(request);
  if (!auth.authorized) {
    Object.entries(HEADERS).forEach(([key, value]) => auth.response.headers.set(key, value));
    return { ok: false as const, response: auth.response };
  }
  const supabase = getServiceClient();
  if (!supabase) return { ok: false as const, response: json({ error: "サーバー設定を確認してください" }, 500) };
  return { ok: true as const, userId: auth.userId, supabase };
}

export async function GET(request: NextRequest) {
  const auth = await authorize(request);
  if (!auth.ok) return auth.response;

  const { data: user, error: userError } = await auth.supabase
    .from("users")
    .select("id,user_type")
    .eq("line_user_id", auth.userId)
    .maybeSingle();
  if (userError || !user) return json({ error: "管理者アカウントを確認できません" }, 404);

  const [{ data: performer, error: performerError }, { data: facility, error: facilityError }, { data: state, error: stateError }] = await Promise.all([
    auth.supabase.from("performers").select("id").eq("user_id", user.id).maybeSingle(),
    auth.supabase.from("facilities").select("id").eq("user_id", user.id).maybeSingle(),
    auth.supabase.from("admin_role_access").select("performer_enabled,facility_enabled").eq("user_id", user.id).maybeSingle(),
  ]);
  if (stateError || performerError || facilityError) return json({ error: "ロール状態を取得できません。DBマイグレーションの適用状態を確認してください" }, 500);

  const selectedRole = readAdminRoleCookie(request);
  const selectedRoleEnabled = selectedRole
    ? (state ? (selectedRole === "performer" ? state.performer_enabled : state.facility_enabled) : user.user_type === selectedRole)
    : false;
  return json({
    performer: { available: Boolean(performer), enabled: state ? state.performer_enabled : user.user_type === "performer" && Boolean(performer) },
    facility: { available: Boolean(facility), enabled: state ? state.facility_enabled : user.user_type === "facility" && Boolean(facility) },
    activeRole: selectedRoleEnabled ? selectedRole : null,
  });
}

export async function PATCH(request: NextRequest) {
  if (!sameOrigin(request)) return json({ error: "不正なリクエストです" }, 403);
  const auth = await authorize(request);
  if (!auth.ok) return auth.response;

  let body: unknown;
  try { body = await request.json(); } catch { return json({ error: "入力内容を確認してください" }, 400); }
  if (!body || typeof body !== "object" || Array.isArray(body)) return json({ error: "入力内容を確認してください" }, 400);
  const value = body as Record<string, unknown>;
  if (!(value.role === "performer" || value.role === "facility") || typeof value.enabled !== "boolean") {
    return json({ error: "role と enabled を指定してください" }, 400);
  }

  const { data, error } = await auth.supabase.rpc("admin_set_own_role_access", {
    p_line_user_id: auth.userId,
    p_role: value.role,
    p_enabled: value.enabled,
  });
  if (error) {
    console.error("Admin role access update failed", { code: error.code });
    return json({ error: "ロール状態を更新できません。DBマイグレーションの適用状態を確認してください" }, 500);
  }
  if (!data || typeof data !== "object" || Array.isArray(data)) return json({ error: "更新結果を確認できませんでした" }, 500);
  const result = data as Record<string, unknown>;
  if (result.success !== true) return json({ error: result.error ?? "ロール状態を更新できません" }, 409);
  return json(result);
}
