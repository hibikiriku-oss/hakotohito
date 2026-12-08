
import { NextRequest, NextResponse } from "next/server";
import { createLazySupabaseClient } from "@/lib/supabase-server";
import { verifyLineBearerToken } from "@/lib/line-auth";
import {
  PROXY_SESSION_COOKIE,
  getProxyOperationContext,
  proxyUnauthorizedResponse,
} from "@/lib/proxy-operation";

export const dynamic = "force-dynamic";

const supabase = createLazySupabaseClient(undefined);

const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
  Vary: "Cookie, Authorization",
};

function jsonResponse(
  body: Record<string, unknown>,
  status = 200
) {
  return NextResponse.json(body, {
    status,
    headers: NO_STORE_HEADERS,
  });
}

export async function GET(request: NextRequest) {
  try {
    if (request.cookies.has(PROXY_SESSION_COOKIE)) {
      const proxyContext = await getProxyOperationContext(request);

      // 代理Cookieがあるのに有効なセッションを取得できない場合は、
      // 通常のLINE認証へフォールバックさせない
      if (!proxyContext) {
        return proxyUnauthorizedResponse();
      }

      return jsonResponse({
        success: true,
        coinBalance: proxyContext.target.coin_balance ?? 0,
        userType: proxyContext.target.user_type,
      });
    }

    const authorization = request.headers.get("authorization");
    const match = authorization?.match(/^Bearer\s+(.+)$/i);
    const bearerToken = match?.[1]?.trim() ?? "";

    if (!bearerToken) {
      return jsonResponse(
        {
          error:
            "LINEの本人確認情報がありません。再ログインしてください。",
        },
        401
      );
    }

    const verified = await verifyLineBearerToken(bearerToken);

    if (!verified?.userId) {
      return jsonResponse(
        {
          error:
            "LINEの本人確認に失敗しました。再ログインしてください。",
        },
        401
      );
    }

    const { data: user, error: userError } = await supabase
      .from("users")
      .select("id, user_type, coin_balance")
      .eq("line_user_id", verified.userId)
      .eq("account_status", "active")
      .maybeSingle();

    if (userError) {
      console.error(
        "コイン残高取得エラー:",
        userError.code ?? "UNKNOWN"
      );

      return jsonResponse(
        { error: "コイン残高の取得に失敗しました。" },
        500
      );
    }

    if (!user) {
      return jsonResponse(
        { error: "ユーザーが見つかりません。" },
        404
      );
    }

    return jsonResponse({
      success: true,
      coinBalance: user.coin_balance ?? 0,
      userType: user.user_type,
    });
  } catch (error) {
    console.error(
      "コイン残高APIエラー:",
      error instanceof Error ? error.name : "UNKNOWN"
    );

    return jsonResponse(
      { error: "コイン残高の取得に失敗しました。" },
      500
    );
  }
}
