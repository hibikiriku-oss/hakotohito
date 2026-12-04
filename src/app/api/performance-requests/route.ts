import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import Holidays from "date-holidays";
import { areaMatches } from "@/lib/area-matching";
import { verifyLineIdToken } from "@/lib/line-auth";

const supabase = createClient(
  process.env.NEXT_PUBLIC_SUPABASE_URL!,
  process.env.SUPABASE_SERVICE_ROLE_KEY!
);

const PAGE_SIZE_MAX = 10;
const FETCH_BATCH_SIZE = 1000;

const VALID_TARGET_LEVELS = ["beginner", "amateur", "pro"] as const;

type TargetLevel = (typeof VALID_TARGET_LEVELS)[number];
type DateType = "weekday" | "weekendHoliday" | "";

function normalizeTime(value: string | null | undefined) {
  return value ? value.slice(0, 5) : "";
}

// 日本時間で今日の日付を YYYY-MM-DD 形式で取得
function getJapanToday(): string {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Tokyo",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(new Date());

  const year = parts.find((part) => part.type === "year")?.value;
  const month = parts.find((part) => part.type === "month")?.value;
  const day = parts.find((part) => part.type === "day")?.value;

  return `${year}-${month}-${day}`;
}

// 実在する日付かどうかも検証
function isValidDate(value: string) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;

  const [year, month, day] = value.split("-").map(Number);
  const date = new Date(Date.UTC(year, month - 1, day));

  return (
    date.getUTCFullYear() === year &&
    date.getUTCMonth() === month - 1 &&
    date.getUTCDate() === day
  );
}

function isValidTime(value: string) {
  if (!/^\d{2}:\d{2}$/.test(value)) return false;

  const [hours, minutes] = value.split(":").map(Number);

  return hours >= 0 && hours <= 23 && minutes >= 0 && minutes <= 59;
}

function getJapanHolidayDates(years: number[]) {
  const holidayCalendar = new Holidays("JP");
  const holidayDates = new Set<string>();

  for (const year of Array.from(new Set(years))) {
    for (const holiday of holidayCalendar.getHolidays(year)) {
      if (holiday.type !== "public") continue;

      const date = String(holiday.date).slice(0, 10);
      if (isValidDate(date)) holidayDates.add(date);
    }
  }

  return holidayDates;
}

function matchesDateType(
  date: string,
  dateType: DateType,
  holidayDates: Set<string>
) {
  if (!dateType) return true;

  const day = new Date(`${date}T12:00:00+09:00`).getDay();
  const isWeekend = day === 0 || day === 6;
  const isHoliday = holidayDates.has(date);

  if (dateType === "weekday") return !isWeekend && !isHoliday;
  if (dateType === "weekendHoliday") return isWeekend || isHoliday;

  return true;
}

function matchesTimeRange(
  requestStart: string,
  requestEnd: string,
  filterStart: string,
  filterEnd: string
) {
  if (!filterStart && !filterEnd) return true;

  const start = normalizeTime(requestStart);
  const end = normalizeTime(requestEnd);

  if (filterStart && filterEnd) {
    return start < filterEnd && end > filterStart;
  }

  if (filterStart) return end > filterStart;

  return start < filterEnd;
}

/**
 * LINEログイン中の演奏者の活動エリアを取得します。
 * areas に有効な値があれば areas を優先し、
 * 空の場合のみ従来の area を使用します。
 */
async function isPerformerUser(lineUserId: string): Promise<boolean> {
  const { data: user, error } = await supabase
    .from("users")
    .select("user_type")
    .eq("line_user_id", lineUserId)
    .eq("account_status", "active")
    .maybeSingle();

  if (error) {
    throw new Error("閲覧ユーザーの確認に失敗しました");
  }

  return user?.user_type === "performer";
}

async function getPerformerAreas(lineUserId: string): Promise<string[]> {
  const { data: user, error: userError } = await supabase
    .from("users")
    .select("id")
    .eq("line_user_id", lineUserId)
    .eq("account_status", "active")
    .maybeSingle();

  if (userError) {
    throw new Error(`ユーザー取得エラー: ${userError.message}`);
  }

  if (!user) return [];

  const { data: performer, error: performerError } = await supabase
    .from("performers")
    .select("area, areas")
    .eq("user_id", user.id)
    .maybeSingle();

  if (performerError) {
    throw new Error(`演奏者プロフィール取得エラー: ${performerError.message}`);
  }

  if (!performer) return [];

  const savedAreas = Array.isArray(performer.areas)
    ? performer.areas
        .filter(
          (value): value is string =>
            typeof value === "string" && value.trim().length > 0
        )
        .map((value) => value.trim())
    : [];

  // areas に有効な値があれば、新形式の areas だけを使用
  if (savedAreas.length > 0) {
    return Array.from(new Set(savedAreas));
  }

  // areas が空の場合のみ、旧形式の area を使用
  return typeof performer.area === "string" && performer.area.trim()
    ? [performer.area.trim()]
    : [];
}

// 演奏依頼一覧取得
export async function GET(request: NextRequest) {
  try {
    const { searchParams } = new URL(request.url);
    const today = getJapanToday();

    const page = Math.max(
      1,
      Number.parseInt(searchParams.get("page") || "1", 10) || 1
    );

    const limit = Math.min(
      PAGE_SIZE_MAX,
      Math.max(
        1,
        Number.parseInt(searchParams.get("limit") || "10", 10) || 10
      )
    );

    const keyword = (searchParams.get("keyword") || "").trim();
    const area = searchParams.get("area") || "";
    const instrument = searchParams.get("instrument") || "";
    const genre = searchParams.get("genre") || "";
    const date = searchParams.get("date") || "";
    const dateFrom = searchParams.get("dateFrom") || "";
    const dateTo = searchParams.get("dateTo") || "";
    const dateType = (searchParams.get("dateType") || "") as DateType;
    const timePreset = searchParams.get("timePreset") || "";
    const requestedTimeStart = searchParams.get("timeStart") || "";
    const requestedTimeEnd = searchParams.get("timeEnd") || "";
    const rewardOnly = searchParams.get("rewardOnly") === "true";
    const sort = searchParams.get("sort") || "newest";
    const requestType = searchParams.get("requestType") || "performance";

    if (!["performance", "events", "event", "rental"].includes(requestType)) {
      return NextResponse.json(
        { error: "募集タイプの指定が正しくありません" },
        { status: 400 }
      );
    }

    if (
      dateType &&
      dateType !== "weekday" &&
      dateType !== "weekendHoliday"
    ) {
      return NextResponse.json(
        { error: "開催日の指定が正しくありません" },
        { status: 400 }
      );
    }

    if (date && !isValidDate(date)) {
      return NextResponse.json(
        { error: "開催日の形式が正しくありません" },
        { status: 400 }
      );
    }

    if (
      (dateFrom && !isValidDate(dateFrom)) ||
      (dateTo && !isValidDate(dateTo))
    ) {
      return NextResponse.json(
        { error: "日付範囲の形式が正しくありません" },
        { status: 400 }
      );
    }

    if (dateFrom && dateTo && dateFrom > dateTo) {
      return NextResponse.json(
        { error: "開始日は終了日以前の日付にしてください" },
        { status: 400 }
      );
    }

    if (
      (requestedTimeStart && !isValidTime(requestedTimeStart)) ||
      (requestedTimeEnd && !isValidTime(requestedTimeEnd))
    ) {
      return NextResponse.json(
        { error: "時刻の形式が正しくありません" },
        { status: 400 }
      );
    }

    let timeStart = requestedTimeStart;
    let timeEnd = requestedTimeEnd;

    if (timePreset === "morning") {
      timeStart = "06:00";
      timeEnd = "12:00";
    } else if (timePreset === "afternoon") {
      timeStart = "12:00";
      timeEnd = "17:00";
    } else if (timePreset === "evening") {
      timeStart = "17:00";
      timeEnd = "23:59";
    }

    if (timeStart && timeEnd && timeStart >= timeEnd) {
      return NextResponse.json(
        { error: "終了時刻は開始時刻より後にしてください" },
        { status: 400 }
      );
    }

    // IDトークンが送信された場合は本人確認し、活動エリアを自動適用します。
    // 未ログインの案件検索は引き続き許可します。
    const authorization = request.headers.get("authorization");
    const idToken = authorization?.startsWith("Bearer ")
      ? authorization.slice("Bearer ".length)
      : "";

    let lineUserId: string | null = null;

    if (idToken) {
      const verified = await verifyLineIdToken(idToken);

      if (!verified) {
        return NextResponse.json(
          {
            error: "LINEの本人確認に失敗しました。再ログインしてください。",
          },
          { status: 401 }
        );
      }

      lineUserId = verified.userId;
    }

    const canViewPerformerDetails = lineUserId
      ? await isPerformerUser(lineUserId)
      : false;

    const performerAreas = canViewPerformerDetails && lineUserId
      ? await getPerformerAreas(lineUserId)
      : null;

    const escapedKeyword = keyword.replace(/[,%()]/g, " ");
    const allMatchingRequests: Record<string, any>[] = [];

    for (let offset = 0; ; offset += FETCH_BATCH_SIZE) {
      let query = supabase
        .from("performance_requests")
        .select(`
          id,
          title,
          description,
          performance_date,
          application_deadline,
          start_time,
          end_time,
          area,
          venue_address,
          instruments,
          genres,
          reward,
          request_type,
          max_participants,
          participation_fee,
          rental_fee,
          target_levels,
          status,
          created_at,
          facilities!inner (
            name,
            facility_type,
            users!inner(id)
          )
        `)
        .eq("facilities.users.account_status", "active")
        .eq("status", "open")
        .is("deleted_at", null)
        .gte("application_deadline", today);

      if (requestType === "performance") {
        query = query.eq("request_type", "performance");
      } else if (requestType === "event") {
        query = query.in("request_type", [
          "live",
          "festival",
          "session",
        ]);
      } else if (requestType === "rental") {
        query = query.eq("request_type", "rental");
      } else {
        query = query.in("request_type", [
          "live",
          "festival",
          "session",
          "rental",
        ]);
      }

      if (escapedKeyword.trim()) {
        query = query.or(
          `title.ilike.%${escapedKeyword.trim()}%,description.ilike.%${escapedKeyword.trim()}%`
        );
      }

      if (area) {
        query = query.eq("area", area);
      }

      if (instrument) {
        query = query.contains("instruments", [instrument]);
      }

      if (genre) {
        query = query.contains("genres", [genre]);
      }

      if (date) {
        query = query.eq("performance_date", date);
      }

      if (dateFrom) {
        query = query.gte("performance_date", dateFrom);
      }

      if (dateTo) {
        query = query.lte("performance_date", dateTo);
      }

      if (rewardOnly) {
        query = query.gt("reward", 0);
      }

      query = query
        .order("created_at", { ascending: false })
        .range(offset, offset + FETCH_BATCH_SIZE - 1);

      const { data, error } = await query;

      if (error) {
        console.error("演奏依頼一覧取得エラー:", error);
        return NextResponse.json(
          { error: "演奏依頼一覧の取得に失敗しました" },
          { status: 500, headers: { "Cache-Control": "no-store" } }
        );
      }

      const batch = data || [];
      allMatchingRequests.push(...batch);

      if (batch.length < FETCH_BATCH_SIZE) break;
    }

    let filteredRequests = allMatchingRequests;

    // 活動エリアの自動絞り込み。エリア未設定の案件は除外しません。
    if (performerAreas !== null && performerAreas.length > 0) {
      filteredRequests = filteredRequests.filter((item) => {
        const requestArea =
          typeof item.area === "string" ? item.area.trim() : "";

        if (!requestArea) return true;

        return performerAreas.some((performerArea) =>
          areaMatches(performerArea, requestArea)
        );
      });
    }

    if (dateType) {
      const years = filteredRequests.map((item) =>
        Number(String(item.performance_date).slice(0, 4))
      );

      const holidayDates = getJapanHolidayDates(years);

      filteredRequests = filteredRequests.filter((item) =>
        matchesDateType(
          String(item.performance_date).slice(0, 10),
          dateType,
          holidayDates
        )
      );
    }

    if (timeStart || timeEnd) {
      filteredRequests = filteredRequests.filter((item) =>
        matchesTimeRange(
          item.start_time,
          item.end_time,
          timeStart,
          timeEnd
        )
      );
    }

    if (sort === "date") {
      filteredRequests.sort((a, b) => {
        const dateComparison = String(a.performance_date).localeCompare(
          String(b.performance_date)
        );

        if (dateComparison !== 0) return dateComparison;

        return String(b.created_at).localeCompare(String(a.created_at));
      });
    } else {
      filteredRequests.sort((a, b) => {
        const createdComparison = String(b.created_at).localeCompare(
          String(a.created_at)
        );

        if (createdComparison !== 0) return createdComparison;

        return String(b.id).localeCompare(String(a.id));
      });
    }

    const total = filteredRequests.length;
    const from = (page - 1) * limit;
    const selectedRequests = filteredRequests.slice(
      from,
      from + limit
    );

    // 未ログイン利用者には施設プロフィール情報を返さない。
    // selectedRequests の型を維持したまま施設情報だけを null にする。
    const requests: typeof selectedRequests = selectedRequests.map((item) => {
      const facility = item.facilities;
      const safeFacility = facility && typeof facility === "object"
        ? (() => {
            const { users: _ownerJoin, ...publicFacility } = facility as any;
            return publicFacility;
          })()
        : facility;

      return canViewPerformerDetails
        ? { ...item, facilities: safeFacility }
        : {
            ...item,
            venue_address: null,
            facilities: null,
          };
    });

    // ログイン中の演奏者の応募状況を取得
    let requestsWithApplicationStatus: Array<(typeof requests)[number] & { application_status: string | null }> = requests.map((item) => ({
      ...item,
      application_status: null as string | null,
    }));

    if (canViewPerformerDetails && lineUserId && requests.length > 0) {
      const { data: user, error: userError } = await supabase
        .from("users")
        .select("id")
        .eq("line_user_id", lineUserId)
        .eq("account_status", "active")
        .maybeSingle();

      if (userError) {
        throw new Error(`ユーザー取得エラー: ${userError.message}`);
      }

      if (user) {
        const { data: performer, error: performerError } = await supabase
          .from("performers")
          .select("id")
          .eq("user_id", user.id)
          .maybeSingle();

        if (performerError) {
          throw new Error(
            `演奏者プロフィール取得エラー: ${performerError.message}`
          );
        }

        if (performer) {
          const requestIds = requests.map((item) => item.id);

          const { data: applications, error: applicationsError } =
            await supabase
              .from("applications")
              .select("request_id, status")
              .eq("performer_id", performer.id)
              .in("request_id", requestIds);

          if (applicationsError) {
            throw new Error(
              `応募状況取得エラー: ${applicationsError.message}`
            );
          }

          const applicationStatusByRequestId = new Map(
            (applications || []).map((application) => [
              application.request_id,
              application.status,
            ])
          );

          requestsWithApplicationStatus = requests.map((item) => ({
            ...item,
            application_status:
              applicationStatusByRequestId.get(item.id) ?? null,
          }));
        }
      }
    }

    return NextResponse.json(
      {
        requests: requestsWithApplicationStatus.map((item) => ({
          ...item,
          request_type: item.request_type === "festival" ? "live" : item.request_type,
        })),
        total,
        page,
        limit,
        totalPages: Math.ceil(total / limit),
      },
      { headers: { "Cache-Control": "no-store, no-cache, must-revalidate" } }
    );
  } catch (error) {
    console.error("演奏依頼一覧APIエラー:", error);

    return NextResponse.json(
      { error: "サーバーエラーが発生しました" },
      { status: 500 }
    );
  }
}

// 演奏依頼登録
export async function POST(request: NextRequest) {
  try {
    const body = await request.json();

    const {
      title,
      description,
      performanceDate,
      applicationDeadline,
      startTime,
      endTime,
      area,
      instruments,
      genres,
      reward,
      targetLevels,
      requestType = "performance",
      maxParticipants,
      participationFee,
      rentalFee,
      venue_address,
    } = body;

    const venueAddress =
      typeof venue_address === "string" ? venue_address.trim() : "";

    if (venue_address != null && typeof venue_address !== "string") {
      return NextResponse.json(
        { error: "開催場所住所の形式が正しくありません" },
        { status: 400 }
      );
    }

    if (venueAddress.length > 500) {
      return NextResponse.json(
        { error: "開催場所住所は500文字以内で入力してください" },
        { status: 400 }
      );
    }

    if (
      !title ||
      !performanceDate ||
      !applicationDeadline ||
      !startTime ||
      !endTime
    ) {
      return NextResponse.json(
        { error: "必須項目が入力されていません" },
        { status: 400 }
      );
    }

    if (
      typeof performanceDate !== "string" ||
      !isValidDate(performanceDate) ||
      typeof applicationDeadline !== "string" ||
      !isValidDate(applicationDeadline)
    ) {
      return NextResponse.json(
        { error: "演奏日または応募期限の日付が正しくありません" },
        { status: 400 }
      );
    }

    const validRequestTypes = [
      "performance",
      "live",
      "festival",
      "session",
      "rental",
    ];

    if (
      typeof requestType !== "string" ||
      !validRequestTypes.includes(requestType)
    ) {
      return NextResponse.json(
        { error: "募集タイプが正しくありません" },
        { status: 400 }
      );
    }

    if (
      requestType !== "performance" && requestType !== "rental" &&
      (!Number.isInteger(Number(maxParticipants)) ||
        Number(maxParticipants) < 1)
    ) {
      return NextResponse.json(
        { error: "最大参加人数は1人以上で入力してください" },
        { status: 400 }
      );
    }

    if (
      participationFee != null &&
      participationFee !== "" &&
      (!Number.isInteger(Number(participationFee)) ||
        Number(participationFee) < 0)
    ) {
      return NextResponse.json(
        { error: "参加費は0円以上の整数で入力してください" },
        { status: 400 }
      );
    }

    if (
      rentalFee != null &&
      rentalFee !== "" &&
      (!Number.isInteger(Number(rentalFee)) ||
        Number(rentalFee) < 0)
    ) {
      return NextResponse.json(
        { error: "レンタル利用料金は0円以上の整数で入力してください" },
        { status: 400 }
      );
    }

    if (
      !["rental", "session"].includes(requestType) &&
      reward != null &&
      reward !== "" &&
      (!Number.isInteger(Number(reward)) || Number(reward) < 0)
    ) {
      return NextResponse.json(
        { error: "謝礼は0円以上の整数で入力してください" },
        { status: 400 }
      );
    }

    if (
      ["performance", "live", "festival", "session"].includes(requestType) &&
      rentalFee != null &&
      rentalFee !== ""
    ) {
      return NextResponse.json(
        { error: "レンタル以外では利用料金を設定できません" },
        { status: 400 }
      );
    }

    if (
      requestType === "rental" &&
      participationFee != null &&
      participationFee !== ""
    ) {
      return NextResponse.json(
        { error: "参加費を設定できるのはライブ・フェス・セッションです" },
        { status: 400 }
      );
    }

    const today = getJapanToday();

    if (performanceDate <= today) {
      return NextResponse.json(
        { error: "演奏日は日本時間で明日以降の日付を選択してください" },
        { status: 400 }
      );
    }

    if (applicationDeadline < today) {
      return NextResponse.json(
        { error: "応募期限は日本時間で今日以降の日付を選択してください" },
        { status: 400 }
      );
    }

    if (requestType === "session" ? applicationDeadline > performanceDate : applicationDeadline >= performanceDate) {
      return NextResponse.json(
        { error: requestType === "session" ? "セッションの応募期限は開催日当日までに設定してください" : "応募期限は演奏日の前日までに設定してください" },
        { status: 400 }
      );
    }

    if (
      typeof startTime !== "string" ||
      !isValidTime(startTime) ||
      typeof endTime !== "string" ||
      !isValidTime(endTime)
    ) {
      return NextResponse.json(
        { error: "演奏時間の形式が正しくありません" },
        { status: 400 }
      );
    }

    if (startTime >= endTime) {
      return NextResponse.json(
        { error: "終了時間は開始時間より後にしてください" },
        { status: 400 }
      );
    }

    if (
      requestType !== "rental" && (
        !Array.isArray(targetLevels) ||
        targetLevels.length === 0 ||
        !targetLevels.every(
          (level: unknown): level is TargetLevel =>
            typeof level === "string" &&
            VALID_TARGET_LEVELS.includes(level as TargetLevel)
        )
      )
    ) {
      return NextResponse.json(
        {
          error:
            "募集対象レベルを1つ以上選択してください。選択できるレベルは初心者・アマチュア・プロです。",
        },
        { status: 400 }
      );
    }

    const normalizedTargetLevels = requestType === "rental"
      ? [...VALID_TARGET_LEVELS]
      : Array.from(new Set<TargetLevel>(targetLevels));

    if (reward != null && reward !== "" && Number(reward) > 0 && normalizedTargetLevels.includes("beginner") && !["session", "rental"].includes(requestType)) {
      return NextResponse.json(
        { error: "謝礼ありの案件では初心者を募集対象にできません。アマチュア・プロから選択してください。" },
        { status: 400 }
      );
    }

    const authorization = request.headers.get("authorization");
    const idToken = authorization?.startsWith("Bearer ")
      ? authorization.slice("Bearer ".length)
      : "";

    if (!idToken) {
      return NextResponse.json(
        {
          error: "LINEの本人確認情報がありません。再ログインしてください。",
        },
        { status: 401 }
      );
    }

    const verified = await verifyLineIdToken(idToken);

    if (!verified) {
      return NextResponse.json(
        {
          error: "LINEの本人確認に失敗しました。再ログインしてください。",
        },
        { status: 401 }
      );
    }

    const lineUserId = verified.userId;

    const { data: user, error: userError } = await supabase
      .from("users")
      .select("id")
      .eq("line_user_id", lineUserId)
      .eq("account_status", "active")
      .single();

    if (userError || !user) {
      console.error("ユーザー取得エラー:", userError);
      return NextResponse.json(
        { error: "ユーザー情報が見つかりません" },
        { status: 404 }
      );
    }

    const { data: facility, error: facilityError } = await supabase
      .from("facilities")
      .select("id")
      .eq("user_id", user.id)
      .single();

    if (facilityError || !facility) {
      console.error("施設取得エラー:", facilityError);
      return NextResponse.json(
        { error: "施設プロフィールが見つかりません" },
        { status: 404 }
      );
    }

    const { data, error } = await supabase
      .from("performance_requests")
      .insert({
        facility_id: facility.id,
        title: title.trim(),
        description: description || null,
        performance_date: performanceDate,
        application_deadline: applicationDeadline,
        start_time: startTime,
        end_time: endTime,
        area: area || null,
        venue_address: venueAddress || null,
        instruments: requestType === "rental" ? [] : Array.isArray(instruments) ? instruments : [],
        genres: requestType === "rental" ? [] : Array.isArray(genres) ? genres : [],
        reward:
          ["rental", "session"].includes(requestType)
            ? null
            : reward !== "" && reward !== null && reward !== undefined
              ? Number(reward)
              : null,
        request_type: requestType === "festival" ? "live" : requestType,
        max_participants:
          requestType === "rental" ? 1 : requestType !== "performance" ? Number(maxParticipants) : null,
        participation_fee:
          ["live", "festival", "session"].includes(requestType) &&
          participationFee !== "" &&
          participationFee != null
            ? Number(participationFee)
            : null,
        rental_fee:
          requestType === "rental" &&
          rentalFee !== "" &&
          rentalFee != null
            ? Number(rentalFee)
            : null,
        target_levels: normalizedTargetLevels,
        status: "open",
      })
      .select()
      .single();

    if (error) {
      console.error("演奏依頼登録エラー:", error);
      return NextResponse.json(
        { error: "演奏依頼の登録に失敗しました" },
        { status: 500, headers: { "Cache-Control": "no-store" } }
      );
    }

    return NextResponse.json({
      success: true,
      request: data,
    });
  } catch (error) {
    console.error("演奏依頼APIエラー:", error);
    return NextResponse.json(
      { error: "サーバーエラーが発生しました" },
      { status: 500 }
    );
  }
}