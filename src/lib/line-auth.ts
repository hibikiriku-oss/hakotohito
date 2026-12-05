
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

type LineAccessTokenVerifyResponse = {
  client_id?: string;
  expires_in?: number;
  scope?: string;
};

type LineProfileResponse = {
  userId?: string;
};

// IDトークンをLINE公式APIで検証する。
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
      signal: AbortSignal.timeout(8000),
    });

    if (!response.ok) {
      const errorBody = await response.json().catch(() => null);
      const errorInfo =
        errorBody && typeof errorBody === "object"
          ? {
              error: typeof errorBody.error === "string" ? errorBody.error.slice(0, 100) : undefined,
              errorDescription: typeof errorBody.error_description === "string" ? errorBody.error_description.slice(0, 200) : undefined,
            }
          : {};
      console.error("LINE IDトークン検証失敗", {
        status: response.status,
        ...errorInfo,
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
    console.error("LINE IDトークン検証エラー:", error instanceof Error ? error.name : "UNKNOWN");
    return null;
  }
}

// アクセストークンをLINE公式APIで検証し、ユーザーIDを取得する。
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

// BearerトークンをIDトークンとして検証し、
// 失敗した場合はアクセストークンとして検証する。
export async function verifyLineBearerToken(
  token: string
): Promise<{ userId: string } | null> {
  if (!token) {
    return null;
  }

  const parts = token.split(".");

  // JWT形式なら、まずIDトークンとして検証する。
  if (parts.length === 3) {
    const idTokenResult = await verifyLineIdToken(token);

    if (idTokenResult) {
      return idTokenResult;
    }
  }

  // IDトークンでない場合、またはIDトークン検証に失敗した場合、
  // LINE公式APIでアクセストークンとして検証する。
  return verifyLineAccessToken(token);
}
