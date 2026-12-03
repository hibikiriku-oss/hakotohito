import "server-only";

import { NextRequest, NextResponse } from "next/server";
import { verifyLineIdToken } from "@/lib/line-auth";

function privateError(message: string, status: number) {
  return NextResponse.json(
    { error: message },
    {
      status,
      headers: {
        "Cache-Control": "no-store, no-cache, must-revalidate",
        Pragma: "no-cache",
        Expires: "0",
      },
    }
  );
}

export async function requireAdmin(
  request: NextRequest
): Promise<
  | { authorized: true; userId: string }
  | { authorized: false; response: NextResponse }
> {
  const adminLineUserId = process.env.ADMIN_LINE_USER_ID?.trim();

  if (!adminLineUserId) {
    console.error("ADMIN_LINE_USER_ID is not configured");

    return {
      authorized: false,
      response: privateError("Admin configuration is missing", 500),
    };
  }

  const authorization = request.headers.get("authorization");
  const match = authorization?.match(/^Bearer\s+(.+)$/i);
  const idToken = match?.[1];

  if (!idToken) {
    return {
      authorized: false,
      response: privateError("Authentication required", 401),
    };
  }

  const verified = await verifyLineIdToken(idToken);

  if (!verified?.userId) {
    return {
      authorized: false,
      response: privateError("LINE identity verification failed", 401),
    };
  }

  if (verified.userId !== adminLineUserId) {
    return {
      authorized: false,
      response: privateError("Administrator privileges required", 403),
    };
  }

  // Admin authorization depends on ADMIN_LINE_USER_ID.
  // It does not depend on the ordinary user's account status.
  return {
    authorized: true,
    userId: verified.userId,
  };
}
