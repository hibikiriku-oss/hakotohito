
import "server-only";

const LINE_VERIFY_URL =
  "https://api.line.me/oauth2/v2.1/verify";

type LineVerifyResponse = {
  sub?: string;
  aud?: string;
  exp?: number;
  iss?: string;
};

type LineVerifyErrorResponse = {
  error?: string;
  error_description?: string;
};

type IdTokenPayload = {
  aud?: string | string[];
};

// IDトークンのペイロードからaudだけを取り出す。
// この処理は診断用であり、トークンの正当性を検証するものではない。
function getIdTokenAudience(
  idToken: string
): string | string[] | null {
  try {
    const parts = idToken.split(".");

    if (parts.length !== 3) {
      return null;
    }

    const payload = Buffer.from(parts[1], "base64url").toString("utf8");
    const decoded = JSON.parse(payload) as IdTokenPayload;

    return decoded.aud ?? null;
  } catch {
    return null;
  }
}

export async function verifyLineIdToken(
  idToken: string
): Promise<{ userId: string } | null> {
  const channelId = process.env.LINE_LOGIN_CHANNEL_ID;

  if (!channelId || !idToken) {
    console.error("LINE IDトークン検証を開始できません", {
      hasChannelId: Boolean(channelId),
      hasIdToken: Boolean(idToken),
    });

    return null;
  }

  try {
    const params = new URLSearchParams({
      id_token: idToken,
      client_id: channelId,
    });

    const response = await fetch(LINE_VERIFY_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
      },
      body: params.toString(),
      cache: "no-store",
    });

    if (!response.ok) {
      const errorBody =
        (await response.json().catch(() => null)) as
          | LineVerifyErrorResponse
          | null;

      console.error("LINE IDトークン検証失敗", {
        status: response.status,
        error: errorBody?.error ?? "UNKNOWN",
        errorDescription:
          errorBody?.error_description ?? "No error description",
        tokenAudience: getIdTokenAudience(idToken),
      });

      return null;
    }

    const result =
      (await response.json()) as LineVerifyResponse;

    const checks = {
      hasSub: Boolean(result.sub),
      audienceMatches: result.aud === channelId,
      issuerMatches: result.iss === "https://access.line.me",
      expirationIsNumber: typeof result.exp === "number",
      tokenNotExpired:
        typeof result.exp === "number" &&
        result.exp > Math.floor(Date.now() / 1000),
    };

    if (
      !checks.hasSub ||
      !checks.audienceMatches ||
      !checks.issuerMatches ||
      !checks.expirationIsNumber ||
      !checks.tokenNotExpired
    ) {
      console.error("LINE IDトークン検証条件不一致", checks);
      return null;
    }

    return { userId: result.sub! };
  } catch (error) {
    console.error(
      "LINE IDトークン検証エラー:",
      error instanceof Error ? error.name : "UNKNOWN"
    );
    return null;
  }
}

