import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { verifyLineIdToken } from "@/lib/line-auth";

const supabase = createClient(
  process.env.NEXT_PUBLIC_SUPABASE_URL!,
  process.env.SUPABASE_SERVICE_ROLE_KEY!
);

export async function GET(request: NextRequest) {
  try {
    const authorization = request.headers.get("authorization");
    const idToken = authorization?.startsWith("Bearer ")
      ? authorization.slice("Bearer ".length)
      : "";

    if (!idToken) {
      return NextResponse.json(
        { error: "ログインが必要です。再ログインしてください。" },
        { status: 401 }
      );
    }

    const verified = await verifyLineIdToken(idToken);

    if (!verified) {
      return NextResponse.json(
        { error: "LINEの本人確認に失敗しました。再ログインしてください。" },
        { status: 401 }
      );
    }

    const { data: user, error: userError } = await supabase
      .from("users")
      .select("id")
      .eq("line_user_id", verified.userId)
      .eq("account_status", "active")
      .maybeSingle();

    if (userError) throw userError;

    if (!user) {
      return NextResponse.json(
        { error: "有効なアカウントが見つかりません。" },
        { status: 403 }
      );
    }

    const { data: performer, error: performerError } = await supabase
      .from("performers")
      .select("id")
      .eq("user_id", user.id)
      .maybeSingle();

    if (performerError) throw performerError;

    if (!performer) {
      return NextResponse.json(
        { error: "演奏者プロフィールが見つかりません。" },
        { status: 404 }
      );
    }

    const performerId = performer.id;

    const offerColumns = `
      id,
      performer_id,
      title,
      area,
      address,
      lesson_date,
      start_time,
      end_time,
      lesson_fee,
      status
    `;

    // 講師として作成した募集
    const { data: ownedOffers, error: ownedError } = await supabase
      .from("lesson_offers")
      .select(offerColumns)
      .eq("performer_id", performerId)
      .order("created_at", { ascending: false });

    if (ownedError) throw ownedError;

    // 受講者として応募した履歴
    const { data: applications, error: applicationsError } =
      await supabase
        .from("lesson_applications")
        .select(`
          id,
          lesson_offer_id,
          applicant_performer_id,
          message,
          status,
          matched_at,
          created_at
        `)
        .eq("applicant_performer_id", performerId)
        .order("created_at", { ascending: false });

    if (applicationsError) throw applicationsError;

    const offerIds = Array.from(
      new Set((applications || []).map((item) => item.lesson_offer_id))
    );

    let appliedOffers: any[] = [];

    if (offerIds.length > 0) {
      const { data, error } = await supabase
        .from("lesson_offers")
        .select(offerColumns)
        .in("id", offerIds);

      if (error) throw error;
      appliedOffers = data || [];
    }

    const offerById = new Map(
      appliedOffers.map((offer) => [offer.id, offer])
    );

    const lessons = [
      ...(ownedOffers || []).map((offer) => ({
        id: `teacher-${offer.id}`,
        offer_id: offer.id,
        role: "teacher",
        title: offer.title,
        area: offer.area,
        address: offer.address,
        lesson_date: offer.lesson_date,
        start_time: offer.start_time,
        end_time: offer.end_time,
        lesson_fee: offer.lesson_fee,
        status: offer.status,
        application_status: null,
      })),

      ...(applications || []).map((application) => {
        const offer = offerById.get(application.lesson_offer_id);

        return {
          id: `student-${application.id}`,
          offer_id: application.lesson_offer_id,
          role: "student",
          title: offer?.title || "レッスン",
          area: offer?.area || null,          
          address:
            application.status === "matched"
              ? offer?.address || null
              : null,
          lesson_date: offer?.lesson_date || null,
          start_time: offer?.start_time || null,
          end_time: offer?.end_time || null,
          lesson_fee: offer?.lesson_fee ?? null,
          status: offer?.status || null,
          application_status: application.status,
        };
      }),
    ];

    return NextResponse.json(
      { lessons },
      {
        headers: {
          "Cache-Control": "private, no-store, max-age=0",
        },
      }
    );
  } catch (error) {
    console.error(
      "マイイベント：レッスン履歴取得エラー",
      error instanceof Error ? error.message : "unknown"
    );

    return NextResponse.json(
      { error: "レッスン履歴を取得できませんでした。" },
      { status: 500 }
    );
  }
}