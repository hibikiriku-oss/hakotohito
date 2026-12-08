
import { NextRequest, NextResponse } from "next/server";
import { requireAdmin } from "@/lib/admin-auth";
import {
  isSameOriginRequest,
  setProxySessionCookie,
  startProxyOperation,
  type ProxyRole,
} from "@/lib/proxy-operation";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const noStore = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
  Vary: "Cookie, Authorization, Origin",
};

function privateJson(
  body: unknown,
  status = 200
) {
  return NextResponse.json(body, {
    status,
    headers: noStore,
  });
}

export async function POST(request: NextRequest) {
  if (!isSameOriginRequest(request)) {
    return privateJson(
      { error: "不正なリクエストです" },
      403
    );
  }

  const auth = await requireAdmin(request);

  if (!auth.authorized) {
    auth.response.headers.set(
      "Cache-Control",
      noStore["Cache-Control"]
    );
    auth.response.headers.set("Pragma", "no-cache");
    auth.response.headers.set("Vary", noStore.Vary);
    return auth.response;
  }

  let body: unknown;

  try {
    body = await request.json();
  } catch {
    return privateJson(
      { error: "リクエスト形式が正しくありません" },
      400
    );
  }

  if (
    typeof body !== "object" ||
    body === null ||
    Array.isArray(body) ||
    !("role" in body) ||
    (body.role !== "facility" && body.role !== "performer")
  ) {
    return privateJson(
      { error: "代理操作するアカウント種別を指定してください" },
      400
    );
  }

  const role: ProxyRole = body.role;

  try {
    const result = await startProxyOperation(
      auth.userId,
      role,
      request
    );

    if (!result.success) {
      result.response.headers.set(
        "Cache-Control",
        noStore["Cache-Control"]
      );
      result.response.headers.set("Pragma", "no-cache");
      result.response.headers.set("Vary", noStore.Vary);
      return result.response;
    }

    const response = privateJson({
      success: true,
      role: result.targetRole,
      redirectTo:
        result.targetRole === "facility"
          ? "/facility/home"
          : "/performer/home",
    });

    setProxySessionCookie(response, result.token);

    return response;
  } catch (error) {
    console.error("Proxy operation start failed", error);

    return privateJson(
      { error: "代理操作を開始できませんでした" },
      500
    );
  }
}
