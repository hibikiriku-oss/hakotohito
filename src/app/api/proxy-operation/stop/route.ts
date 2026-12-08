
import { NextRequest, NextResponse } from "next/server";
import { stopProxyOperation } from "@/lib/proxy-operation";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const noStore = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
  Vary: "Cookie, Origin",
};

export async function POST(request: NextRequest) {
  try {
    const response = await stopProxyOperation(request);

    response.headers.set(
      "Cache-Control",
      noStore["Cache-Control"]
    );
    response.headers.set("Pragma", "no-cache");
    response.headers.set("Expires", "0");
    response.headers.set("Vary", noStore.Vary);

    return response;
  } catch (error) {
    console.error("Proxy operation stop failed", error);

    return NextResponse.json(
      { error: "代理操作を終了できませんでした" },
      { status: 500, headers: noStore }
    );
  }
}
