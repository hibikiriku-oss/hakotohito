
import "server-only";

const LINE_VERIFY_URL =
  "https://api.line.me/oauth2/v2.1/verify";
const LINE_PROFILE_URL =
  "https://api.line.me/v2/profile";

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

type LineAccessTokenVerifyResponse = {
  client_id?: string;
  expires_in?: number;
  scope?: string;
};

type LineProfileResponse = {
  userId?: string;
};

type IdTokenPayload = {
  aud?: string | string[];
};

// IDトークンのペイロードからaudだけを取り出す。
// 診断用であり、トークンの正当性を検証するものではない。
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

// 既存のIDトークン検証。新規登録・既存処理で引き続き使用する。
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

// アクセストークン検証。LINE公式APIからユーザーIDを取得する。
export async function verifyLineAccessToken(
  accessToken: string
): Promise<{ userId: string } | null> {
  const channelId = process.env.LINE_LOGIN_CHANNEL_ID;

  if (!channelId || !accessToken) {
    console.error("LINEアクセストークン検証を開始できません", {
      hasChannelId: Boolean(channelId),
      hasAccessToken: Boolean(accessToken),
    });
    return null;
  }

  try {
    const verifyUrl = new URL(LINE_VERIFY_URL);
    verifyUrl.searchParams.set("access_token", accessToken);

    const verifyResponse = await fetch(verifyUrl.toString(), {
      method: "GET",
      cache: "no-store",
    });

    if (!verifyResponse.ok) {
      console.error("LINEアクセストークン検証失敗", {
        status: verifyResponse.status,
      });
      return null;
    }

    const verifyResult =
      (await verifyResponse.json()) as LineAccessTokenVerifyResponse;

    if (
      verifyResult.client_id !== channelId ||
      typeof verifyResult.expires_in !== "number" ||
      verifyResult.expires_in <= 0
    ) {
      console.error("LINEアクセストークン検証条件不一致", {
        channelMatches: verifyResult.client_id === channelId,
        hasValidExpiration:
          typeof verifyResult.expires_in === "number" &&
          verifyResult.expires_in > 0,
      });
      return null;
    }

    const profileResponse = await fetch(LINE_PROFILE_URL, {
      method: "GET",
      headers: {
        Authorization: `Bearer ${accessToken}`,
      },
      cache: "no-store",
    });

    if (!profileResponse.ok) {
      console.error("LINEプロフィール取得失敗", {
        status: profileResponse.status,
      });
      return null;
    }

    const profile =
      (await profileResponse.json()) as LineProfileResponse;

    if (!profile.userId) {
      console.error("LINEプロフィールにユーザーIDがありません");
      return null;
    }

    return { userId: profile.userId };
  } catch (error) {
    console.error(
      "LINEアクセストークン検証エラー:",
      error instanceof Error ? error.name : "UNKNOWN"
    );
    return null;
  }
}

// Bearerトークンの形式に応じて検証方式を切り替える。
// JWT形式はIDトークン、それ以外はアクセストークンとして検証する。
export async function verifyLineBearerToken(
  token: string
): Promise<{ userId: string } | null> {
  if (!token) {
    return null;
  }

  const parts = token.split(".");

  if (parts.length === 3) {
    return verifyLineIdToken(token);
  }

  return verifyLineAccessToken(token);
}
