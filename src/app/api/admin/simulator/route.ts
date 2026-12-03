import { NextRequest, NextResponse } from "next/server";
import { requireAdmin } from "@/lib/admin-auth";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const headers = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
};

export async function GET(request: NextRequest) {
  try {
    const auth = await requireAdmin(request);

    if (!auth.authorized) {
      auth.response.headers.set(
        "Cache-Control",
        "no-store, no-cache, must-revalidate"
      );
      auth.response.headers.set("Pragma", "no-cache");
      auth.response.headers.set("Expires", "0");
      return auth.response;
    }

    return NextResponse.json(
      { authorized: true, simulator: true },
      { headers }
    );
  } catch (error) {
    console.error("Simulator authentication error:", {
      name: error instanceof Error ? error.name : "UnknownError",
    });

    return NextResponse.json(
      { error: "Authentication failed" },
      { status: 500, headers }
    );
  }
}
