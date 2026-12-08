
import { NextRequest, NextResponse } from "next/server";
import {
  PROXY_SESSION_COOKIE,
  getProxyOperationContext,
} from "@/lib/proxy-operation";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const noStore = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Vary: "Cookie",
};

export async function GET(request: NextRequest) {
  try {
    const hasProxyCookie = request.cookies.has(PROXY_SESSION_COOKIE);
    const context = await getProxyOperationContext(request);

    if (!context) {
      if (hasProxyCookie) {
        return NextResponse.json(
          { error: "代理操作セッションが無効です。再度ログインしてください。" },
          { status: 401, headers: noStore }
        );
      }

      return NextResponse.json(
        { active: false },
        { headers: noStore }
      );
    }

    return NextResponse.json(
      {
        active: true,
        role: context.targetRole,
        target: {
          user_type: context.target.user_type,
          display_name: context.target.display_name,
          picture_url: context.target.picture_url,
          avatar_type: context.target.avatar_type,
          avatar_emoji: context.target.avatar_emoji,
          coin_balance: context.target.coin_balance,
        },
      },
      { headers: noStore }
    );
  } catch (error) {
    console.error("Proxy operation session lookup failed", error);

    return NextResponse.json(
      { error: "代理操作状態を確認できませんでした" },
      { status: 500, headers: noStore }
    );
  }
}
