
import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { verifyLineBearerToken } from "@/lib/line-auth";

export const dynamic = "force-dynamic";

const supabase = createClient(
  process.env.NEXT_PUBLIC_SUPABASE_URL!,
  process.env.SUPABASE_SERVICE_ROLE_KEY!
);

const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  Pragma: "no-cache",
  Expires: "0",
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
    const authorization = request.headers.get("authorization");
    const match = authorization?.match(/^Bearer\s+(.+)$/i);
    const token = match?.[1]?.trim() ?? "";

    if (!token) {
      return jsonResponse(
        {
          error:
            "LINEの本人確認情報がありません。再ログインしてください。",
        },
        401
      );
    }

    const verified = await verifyLineBearerToken(token);

    if (!verified) {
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
      .select("id")
      .eq("line_user_id", verified.userId)
      .eq("account_status", "active")
      .maybeSingle();

    if (userError) {
      console.error(
        "コイン履歴のユーザー取得エラー:",
        userError.code ?? "UNKNOWN"
      );

      return jsonResponse(
        { error: "ユーザー情報の取得に失敗しました。" },
        500
      );
    }

    if (!user) {
      return jsonResponse(
        { error: "ユーザーが見つかりません。" },
        404
      );
    }

    const { data: transactions, error } = await supabase
      .from("coin_transactions")
      .select(
        "id, amount, transaction_type, description, balance_after, created_at"
      )
      .eq("user_id", user.id)
      .order("created_at", { ascending: false })
      .limit(100);

    if (error) {
      console.error(
        "コイン履歴取得エラー:",
        error.code ?? "UNKNOWN"
      );

      return jsonResponse(
        { error: "コイン履歴の取得に失敗しました。" },
        500
      );
    }

    return jsonResponse({
      success: true,
      transactions: transactions ?? [],
    });
  } catch (error) {
    console.error(
      "コイン履歴APIエラー:",
      error instanceof Error ? error.name : "UNKNOWN"
    );

    return jsonResponse(
      { error: "コイン履歴の取得に失敗しました。" },
      500
    );
  }
}
