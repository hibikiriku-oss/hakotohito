
import { NextRequest, NextResponse } from "next/server";
import { createLazySupabaseClient } from "@/lib/supabase-server";
import { verifyLineIdToken } from "@/lib/line-auth";
import {
  getProxyOperationContextOrThrow,
  logProxyOperation,
} from "@/lib/proxy-operation";

const supabase = createLazySupabaseClient(undefined);

export async function GET(
  request: NextRequest,
  context: { params: Promise<{ id: string }> }
) {
  try {
    // 代理操作セッションを優先して確認する。
    // 通常利用時は従来どおりLINE IDトークンを検証する。
    const proxyContext = await getProxyOperationContextOrThrow(request);

    let viewerUserId: string;

    if (proxyContext) {
      if (proxyContext.targetRole !== "performer") {
        return NextResponse.json(
          { error: "演奏者アカウントで操作してください。" },
          { status: 403, headers: { "Cache-Control": "no-store" } }
        );
      }

      viewerUserId = proxyContext.targetUserId;
    } else {
      const authorization = request.headers.get("authorization");
      const token = authorization?.startsWith("Bearer ")
        ? authorization.slice(7).trim()
        : "";

      if (!token) {
        return NextResponse.json(
          { error: "ログインが必要です。" },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }

      const verified = await verifyLineIdToken(token);

      if (!verified) {
        return NextResponse.json(
          { error: "認証に失敗しました。再度ログインしてください。" },
          { status: 401, headers: { "Cache-Control": "no-store" } }
        );
      }

      const { data: viewer, error: viewerError } = await supabase
        .from("users")
        .select("id")
        .eq("line_user_id", verified.userId)
        .eq("account_status", "active")
        .maybeSingle();

      if (viewerError || !viewer) {
        return NextResponse.json(
          { error: "有効なユーザー情報が見つかりません。" },
          { status: 403, headers: { "Cache-Control": "no-store" } }
        );
      }

      viewerUserId = viewer.id;
    }

    const { id } = await context.params;

    if (!id) {
      return NextResponse.json(
        { error: "施設IDが指定されていません。" },
        { status: 400, headers: { "Cache-Control": "no-store" } }
      );
    }

    const { data: facility, error: facilityError } = await supabase
      .from("facilities")
      .select(`
        id,
        user_id,
        name,
        facility_type,
        description,
        users!inner(id)
      `)
      .eq("id", id)
      .eq("users.account_status", "active")
      .maybeSingle();

    if (facilityError) {
      console.error("Facility lookup failed:", facilityError);
      return NextResponse.json(
        { error: "施設情報の取得に失敗しました。" },
        { status: 500, headers: { "Cache-Control": "no-store" } }
      );
    }

    if (!facility) {
      return NextResponse.json(
        { error: "施設が見つかりません。" },
        { status: 404, headers: { "Cache-Control": "no-store" } }
      );
    }

    // 対象アカウントのお気に入り状態を取得する。
    const { data: favorite, error: favoriteError } = await supabase
      .from("favorites")
      .select("id")
      .eq("user_id", viewerUserId)
      .eq("target_user_id", facility.user_id)
      .maybeSingle();

    if (favoriteError) {
      console.error(
        "Facility favorite lookup failed:",
        favoriteError.code ?? "UNKNOWN"
      );
      return NextResponse.json(
        { error: "お気に入り状態の取得に失敗しました。" },
        { status: 500, headers: { "Cache-Control": "no-store" } }
      );
    }

    // 対象施設が登録した演奏案件を取得する。
    const { data: facilityRequests, error: requestsError } = await supabase
      .from("performance_requests")
      .select("id")
      .eq("facility_id", facility.id);

    if (requestsError) {
      console.error(
        "Facility performance requests lookup failed:",
        requestsError
      );
      return NextResponse.json(
        { error: "レビュー情報の取得に失敗しました。" },
        { status: 500, headers: { "Cache-Control": "no-store" } }
      );
    }

    const requestIds = (facilityRequests ?? []).map(
      (performanceRequest) => performanceRequest.id
    );

    let completedMatches: { id: string }[] = [];

    if (requestIds.length > 0) {
      const { data, error: matchesError } = await supabase
        .from("matches")
        .select("id")
        .eq("performance_status", "completed")
        .not("completed_at", "is", null)
        .in("request_id", requestIds);

      if (matchesError) {
        console.error("Completed matches lookup failed:", matchesError);
        return NextResponse.json(
          { error: "レビュー情報の取得に失敗しました。" },
          { status: 500, headers: { "Cache-Control": "no-store" } }
        );
      }

      completedMatches = data ?? [];
    }

    const completedMatchIds = completedMatches.map((match) => match.id);

    let reviews: {
      rating: number;
      comment: string | null;
      created_at: string;
    }[] = [];

    if (completedMatchIds.length > 0) {
      const { data: completedReviews, error: reviewsError } = await supabase
        .from("reviews")
        .select("match_id, rating, comment, created_at")
        .eq("reviewee_id", facility.user_id)
        .in("match_id", completedMatchIds)
        .order("created_at", { ascending: false });

      if (reviewsError) {
        console.error("Reviews lookup failed:", reviewsError);
        return NextResponse.json(
          { error: "レビュー情報の取得に失敗しました。" },
          { status: 500, headers: { "Cache-Control": "no-store" } }
        );
      }

      reviews = (completedReviews ?? []).map((review) => ({
        rating: review.rating,
        comment: review.comment,
        created_at: review.created_at,
      }));
    }

    // 代理操作による閲覧を監査ログに記録する。
    // ログ記録に失敗した場合は代理操作のレスポンスを返さない。
    if (proxyContext) {
      const audit = await logProxyOperation(
        proxyContext,
        request,
        "performer_facility_detail_view",
        { facility_id: id }
      );

      if (!audit.success) {
        return NextResponse.json(
          { error: "操作記録に失敗したため、処理を完了できませんでした。" },
          { status: 500, headers: { "Cache-Control": "no-store" } }
        );
      }
    }

    const reviewCount = reviews.length;
    const rating =
      reviewCount > 0
        ? Number(
            (
              reviews.reduce((sum, review) => sum + review.rating, 0) /
              reviewCount
            ).toFixed(1)
          )
        : null;

    return NextResponse.json(
      {
        facility: {
          id: facility.id,
          name: facility.name,
          facility_type: facility.facility_type,
          description: facility.description,
        },
        is_favorite: Boolean(favorite),
        rating,
        review_count: reviewCount,
        reviews,
      },
      { headers: { "Cache-Control": "no-store" } }
    );
  } catch (error) {
    console.error("Facility API error:", error);
    return NextResponse.json(
      { error: "施設情報の取得中にエラーが発生しました。" },
      { status: 500, headers: { "Cache-Control": "no-store" } }
    );
  }
}
