import "server-only";

import { createHash, randomBytes } from "node:crypto";
import { createClient, SupabaseClient } from "@supabase/supabase-js";
import { NextRequest, NextResponse } from "next/server";

export const PROXY_SESSION_COOKIE = "hakotohito_proxy_session";
export const PROXY_SESSION_TTL_SECONDS = 60 * 60;

export type ProxyRole = "facility" | "performer";

export type ProxyOperationContext = {
  sessionId: string;
  adminLineUserId: string;
  adminUserId: string;
  targetUserId: string;
  targetRole: ProxyRole;
  target: {
    id: string;
    user_type: ProxyRole;
    display_name: string | null;
    picture_url: string | null;
    avatar_type: string | null;
    avatar_emoji: string | null;
    coin_balance: number;
    account_status: string;
  };
};

function getSupabase(): SupabaseClient {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;

  if (!url || !key) {
    throw new Error("Proxy operation Supabase configuration is missing");
  }

  return createClient(url, key, {
    auth: {
      autoRefreshToken: false,
      persistSession: false,
    },
  });
}

function hashToken(token: string): string {
  return createHash("sha256").update(token, "utf8").digest("hex");
}

function noStoreJson(body: Record<string, unknown>, status = 200) {
  return NextResponse.json(body, {
    status,
    headers: {
      "Cache-Control": "no-store, no-cache, must-revalidate",
      Pragma: "no-cache",
      Expires: "0",
    },
  });
}

export function isSameOriginRequest(request: NextRequest): boolean {
  const origin = request.headers.get("origin");
  if (!origin) return false;

  try {
    return new URL(origin).origin === new URL(request.url).origin;
  } catch {
    return false;
  }
}

export function setProxySessionCookie(
  response: NextResponse,
  token: string
): void {
  response.cookies.set({
    name: PROXY_SESSION_COOKIE,
    value: token,
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: "/",
    maxAge: PROXY_SESSION_TTL_SECONDS,
  });
}

export function clearProxySessionCookie(response: NextResponse): void {
  response.cookies.set({
    name: PROXY_SESSION_COOKIE,
    value: "",
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: "/",
    maxAge: 0,
  });
}

export async function startProxyOperation(
  adminLineUserId: string,
  targetRole: ProxyRole,
  request: NextRequest
): Promise<
  | { success: true; token: string; targetUserId: string; targetRole: ProxyRole }
  | { success: false; response: NextResponse }
> {
  const supabase = getSupabase();

  const { data: admin, error: adminError } = await supabase
    .from("users")
    .select("id")
    .eq("line_user_id", adminLineUserId)
    .maybeSingle();

  if (adminError || !admin) {
    return {
      success: false,
      response: noStoreJson({ error: "管理者アカウントを確認できません" }, 403),
    };
  }

  const { data: target, error: targetError } = await supabase
    .from("users")
    .select("id, user_type, account_status")
    .eq("proxy_role", targetRole)
    .is("line_user_id", null)
    .maybeSingle();

  if (targetError || !target || target.user_type !== targetRole || target.account_status !== "active") {
    return {
      success: false,
      response: noStoreJson({ error: "代理操作対象アカウントが未作成、または利用できません" }, 409),
    };
  }

  const token = randomBytes(32).toString("base64url");
  const tokenHash = hashToken(token);
  const expiresAt = new Date(Date.now() + PROXY_SESSION_TTL_SECONDS * 1000).toISOString();

  const { error: revokeError } = await supabase
    .from("proxy_operation_sessions")
    .update({ revoked_at: new Date().toISOString() })
    .eq("admin_user_id", admin.id)
    .is("revoked_at", null);

  if (revokeError) {
    console.error("Proxy operation: failed to revoke previous sessions", {
      code: revokeError.code,
    });
    return {
      success: false,
      response: noStoreJson({ error: "代理操作セッションを開始できません" }, 500),
    };
  }

  const { data: session, error: sessionError } = await supabase
    .from("proxy_operation_sessions")
    .insert({
      token_hash: tokenHash,
      admin_line_user_id: adminLineUserId,
      admin_user_id: admin.id,
      target_user_id: target.id,
      target_role: targetRole,
      expires_at: expiresAt,
    })
    .select("id")
    .single();

  if (sessionError || !session) {
    console.error("Proxy operation: session creation failed", {
      code: sessionError?.code,
    });
    return {
      success: false,
      response: noStoreJson({ error: "代理操作セッションを開始できません" }, 500),
    };
  }

  const { error: auditError } = await supabase
    .from("proxy_operation_audit_logs")
    .insert({
      session_id: session.id,
      admin_line_user_id: adminLineUserId,
      admin_user_id: admin.id,
      target_user_id: target.id,
      target_role: targetRole,
      action: "session_started",
      request_method: request.method,
      request_path: new URL(request.url).pathname,
    });

  if (auditError) {
    await supabase
      .from("proxy_operation_sessions")
      .update({ revoked_at: new Date().toISOString() })
      .eq("id", session.id);

    console.error("Proxy operation: start audit failed", {
      code: auditError.code,
    });
    return {
      success: false,
      response: noStoreJson({ error: "操作記録を保存できないため開始を中止しました" }, 500),
    };
  }

  return {
    success: true,
    token,
    targetUserId: target.id,
    targetRole,
  };
}

export async function getProxyOperationContext(
  request: NextRequest
): Promise<ProxyOperationContext | null> {
  const token = request.cookies.get(PROXY_SESSION_COOKIE)?.value;
  if (!token || token.length < 40 || token.length > 100) return null;

  const supabase = getSupabase();
  const tokenHash = hashToken(token);

  const { data: session, error: sessionError } = await supabase
    .from("proxy_operation_sessions")
    .select("id, admin_line_user_id, admin_user_id, target_user_id, target_role, expires_at, revoked_at")
    .eq("token_hash", tokenHash)
    .maybeSingle();

  if (sessionError || !session || session.revoked_at) return null;
  if (new Date(session.expires_at).getTime() <= Date.now()) return null;
  if (session.target_role !== "facility" && session.target_role !== "performer") return null;


  // Revalidate the administrator against the current environment setting.
  const currentAdminLineUserId = process.env.ADMIN_LINE_USER_ID?.trim();

  if (
    !currentAdminLineUserId ||
    session.admin_line_user_id !== currentAdminLineUserId
  ) {
    return null;
  }

  // Confirm that the administrator's LINE ID still maps to
  // the same database user recorded when the session was created.
  const { data: currentAdmin, error: currentAdminError } = await supabase
    .from("users")
    .select("id")
    .eq("line_user_id", currentAdminLineUserId)
    .maybeSingle();

  if (
    currentAdminError ||
    !currentAdmin ||
    currentAdmin.id !== session.admin_user_id
  ) {
    return null;
  }


  const { data: target, error: targetError } = await supabase
    .from("users")
    .select("id, user_type, display_name, picture_url, avatar_type, avatar_emoji, coin_balance, account_status, proxy_role")
    .eq("id", session.target_user_id)
    .is("line_user_id", null)
    .maybeSingle();

  if (
    targetError ||
    !target ||
    target.proxy_role !== session.target_role ||
    target.user_type !== session.target_role ||
    target.account_status !== "active"
  ) {
    return null;
  }

  return {
    sessionId: session.id,
    adminLineUserId: session.admin_line_user_id,
    adminUserId: session.admin_user_id,
    targetUserId: session.target_user_id,
    targetRole: session.target_role,
    target: {
      id: target.id,
      user_type: target.user_type,
      display_name: target.display_name,
      picture_url: target.picture_url,
      avatar_type: target.avatar_type,
      avatar_emoji: target.avatar_emoji,
      coin_balance: target.coin_balance,
      account_status: target.account_status,
    },
  };
}

/**
 * Proxy-aware routes must not fall back to the administrator's ordinary LINE
 * identity when a proxy cookie is present but invalid or expired.
 * This helper returns null only when no proxy cookie was supplied.
 */
export async function getProxyOperationContextOrThrow(
  request: NextRequest
): Promise<ProxyOperationContext | null> {
  if (!request.cookies.has(PROXY_SESSION_COOKIE)) return null;
  const context = await getProxyOperationContext(request);
  if (!context) {
    throw new Error("INVALID_PROXY_OPERATION_SESSION");
  }
  return context;
}

export async function stopProxyOperation(
  request: NextRequest
): Promise<NextResponse> {
  if (!isSameOriginRequest(request)) {
    return noStoreJson({ error: "不正なリクエストです" }, 403);
  }

  const context = await getProxyOperationContext(request);
  const response = noStoreJson({ success: true });

  if (!context) {
    clearProxySessionCookie(response);
    return response;
  }

  const supabase = getSupabase();
  const now = new Date().toISOString();

  const { error: revokeError } = await supabase
    .from("proxy_operation_sessions")
    .update({ revoked_at: now })
    .eq("id", context.sessionId)
    .is("revoked_at", null);

  if (revokeError) {
    console.error("Proxy operation: session revocation failed", {
      code: revokeError.code,
    });
    return noStoreJson({ error: "代理操作を終了できませんでした" }, 500);
  }

  const { error: auditError } = await supabase
    .from("proxy_operation_audit_logs")
    .insert({
      session_id: context.sessionId,
      admin_line_user_id: context.adminLineUserId,
      admin_user_id: context.adminUserId,
      target_user_id: context.targetUserId,
      target_role: context.targetRole,
      action: "session_stopped",
      request_method: request.method,
      request_path: new URL(request.url).pathname,
    });

  if (auditError) {
    console.error("Proxy operation: stop audit failed", {
      code: auditError.code,
    });
    const failureResponse = noStoreJson(
      { error: "終了記録を保存できませんでした" },
      500
    );
    clearProxySessionCookie(failureResponse);
    return failureResponse;
  }

  clearProxySessionCookie(response);
  return response;
}

export async function logProxyOperation(
  context: ProxyOperationContext,
  request: NextRequest,
  action: string,
  metadata: Record<string, unknown> = {}
): Promise<{ success: boolean }> {
  if (!/^[a-z0-9_]{1,120}$/.test(action)) {
    return { success: false };
  }

  const supabase = getSupabase();
  const { error } = await supabase
    .from("proxy_operation_audit_logs")
    .insert({
      session_id: context.sessionId,
      admin_line_user_id: context.adminLineUserId,
      admin_user_id: context.adminUserId,
      target_user_id: context.targetUserId,
      target_role: context.targetRole,
      action,
      request_method: request.method,
      request_path: new URL(request.url).pathname,
      metadata,
    });

  if (error) {
    console.error("Proxy operation: audit log failed", {
      code: error.code,
      action,
    });
    return { success: false };
  }

  return { success: true };
}
export function proxyUnauthorizedResponse() {
  return noStoreJson({ error: "代理操作セッションが無効です" }, 401);
}