import { NextRequest, NextResponse } from "next/server";
import { createLazySupabaseClient } from "@/lib/supabase-server";
import { verifyLineIdToken } from "@/lib/line-auth";
import {
  PROXY_SESSION_COOKIE,
  getProxyOperationContext,
  logProxyOperation,
  proxyUnauthorizedResponse,
} from "@/lib/proxy-operation";

import { enforceAdminRoleForRequest } from "@/lib/admin-role-context";
function privateJson(body: unknown, init?: ResponseInit) {
  const headers = new Headers(init?.headers);
  headers.set("Cache-Control", "no-store, no-cache, must-revalidate");
  return NextResponse.json(body, { ...init, headers });
}

const supabase = createLazySupabaseClient(undefined);

export async function GET(
  request: NextRequest,
  context: { params: Promise<{ id: string }> }
) {
  try {
    const adminRoleResponse = await enforceAdminRoleForRequest(request, "performer");
    if (adminRoleResponse) return adminRoleResponse;
    const { id } = await context.params;

    if (!id) {
      return privateJson(
        { error: "依頼IDが指定されていません" },
        { status: 400 }
      );
    }

    // ----------------------------------------
    // 1. 通常LINE認証または管理者代理セッション
    // ----------------------------------------
    const hasProxyCookie = request.cookies.has(PROXY_SESSION_COOKIE);
    const proxyContext = await getProxyOperationContext(request);

    // 無効な代理セッションCookieがある場合は通常認証へ流さず拒否
    if (hasProxyCookie && !proxyContext) {
      return proxyUnauthorizedResponse();
    }

    let userId: string;

    if (proxyContext) {
      if (proxyContext.targetRole !== "performer") {
        return privateJson(
          { error: "演奏者アカウントのみ閲覧できます" },
          { status: 403 }
        );
      }

      userId = proxyContext.targetUserId;
    } else {
      // LINE IDトークンを検証
      const authorization = request.headers.get("authorization");
      const idToken = authorization?.startsWith("Bearer ")
        ? authorization.slice("Bearer ".length)
        : "";

      if (!idToken) {
        return privateJson(
          {
            error:
              "LINEの本人確認情報がありません。再ログインしてください。",
          },
          { status: 401 }
        );
      }

      const verified = await verifyLineIdToken(idToken);

      if (!verified) {
        return privateJson(
          {
            error:
              "LINEの本人確認に失敗しました。再ログインしてください。",
          },
          { status: 401 }
        );
      }

      // 通常ユーザーは検証済みLINE IDからDBユーザーを特定
      const { data: user, error: userError } = await supabase
        .from("users")
        .select("id")
        .eq("line_user_id", verified.userId)
        .eq("account_status", "active")
        .single();

      if (userError || !user) {
        return privateJson(
          { error: "ユーザー情報が見つかりません" },
          { status: 404 }
        );
      }

      userId = user.id;
    }

    // ----------------------------------------
    // 2. 演奏者プロフィールを取得
    // ----------------------------------------
    const { data: performer, error: performerError } = await supabase
      .from("performers")
      .select("id")
      .eq("user_id", userId)
      .single();

    if (performerError || !performer) {
      return privateJson(
        { error: "演奏者情報が見つかりません" },
        { status: 404 }
      );
    }

    // ----------------------------------------
    // 3. 依頼詳細を取得
    // ----------------------------------------
    const { data: application, error: applicationError } = await supabase
      .from("applications")
      .select(`
        id,
        request_id,
        performer_id,
        message,
        status,
        source,
        created_at,
        performance_requests (
          id,
          title,
          description,
          performance_date,
          start_time,
          end_time,
          area,
          venue_address,
          instruments,
          genres,
          reward,
          status,
          facility_id,
          facilities (
            id,
            name,
            facility_type,
            description
          )
        )
      `)
      .eq("id", id)
      .eq("performer_id", performer.id)
      .eq("source", "facility_invite")
      .single();

    if (applicationError || !application) {
      return privateJson(
        { error: "依頼が見つかりません" },
        { status: 404 }
      );
    }

    // ----------------------------------------
    // 4. 代理操作の監査ログ
    // ----------------------------------------
    if (proxyContext) {
      const audit = await logProxyOperation(
        proxyContext,
        request,
        "performer_invitation_detail_view",
        { invitation_id: application.id }
      );

      if (!audit.success) {
        return privateJson(
          { error: "操作記録に失敗したため閲覧を中止しました" },
          { status: 500 }
        );
      }
    }

    // ----------------------------------------
    // 5. 公開用データに整形
    // ----------------------------------------
    const {
      request_id: _requestId,
      performer_id: _performerId,
      performance_requests: rawPerformanceRequest,
      ...publicApplication
    } = application as any;

    const performanceRequest = Array.isArray(rawPerformanceRequest)
      ? rawPerformanceRequest[0]
      : rawPerformanceRequest;

    let publicPerformanceRequest = performanceRequest;

    if (performanceRequest && typeof performanceRequest === "object") {
      const {
        id: _performanceRequestId,
        facility_id: _facilityId,
        facilities: rawFacilities,
        ...requestFields
      } = performanceRequest;

      const facility = Array.isArray(rawFacilities)
        ? rawFacilities[0]
        : rawFacilities;

      let publicFacility = facility;

      if (facility && typeof facility === "object") {
        const { id: _facilityId, ...facilityFields } = facility;
        publicFacility = facilityFields;
      }

      publicPerformanceRequest = {
        ...requestFields,
        facilities: publicFacility,
      };
    }

    return privateJson({
      invitation: {
        ...publicApplication,
        performance_requests: publicPerformanceRequest,
      },
    });
  } catch (error) {
    console.error(
      "演奏依頼詳細APIエラー:",
      error instanceof Error ? error.name : "UNKNOWN"
    );

    return privateJson(
      { error: "依頼情報の取得中にエラーが発生しました" },
      { status: 500 }
    );
  }
}
