
"use client";

import liff from "@line/liff";

export class AdminLiffAuthError extends Error {
  constructor(
    message: string,
    public readonly code:
      | "LIFF_ID_MISSING"
      | "LOGIN_REQUIRED"
      | "ID_TOKEN_MISSING"
      | "INITIALIZATION_FAILED"
      | "INITIALIZATION_TIMEOUT"
      | "TOKEN_REFRESH_REQUIRED"
  ) {
    super(message);
    this.name = "AdminLiffAuthError";
  }
}

const INITIALIZATION_TIMEOUT_MS = 15000;
const REAUTH_STORAGE_KEY = "admin_liff_unauthorized_reload";

let initializationPromise: Promise<void> | null = null;
let initializationPath: string | null = null;
let initializationAttempt = 0;

async function initializeLiff(): Promise<void> {
  const liffId = process.env.NEXT_PUBLIC_LIFF_ID;

  if (!liffId) {
    throw new AdminLiffAuthError(
      "LINEの設定が見つかりません。",
      "LIFF_ID_MISSING"
    );
  }

  const currentPath = window.location.pathname;

  // 新しいページに移動した場合はLIFFを再初期化する
  if (
    !initializationPromise ||
    initializationPath !== currentPath
  ) {
    const attempt = ++initializationAttempt;
    initializationPath = currentPath;

    const promise = liff
      .init({
        liffId,
        withLoginOnExternalBrowser: true,
      })
      .catch((error) => {
        if (initializationAttempt === attempt) {
          initializationPromise = null;
          initializationPath = null;
        }
        throw error;
      });

    initializationPromise = promise;
  }

  const currentPromise = initializationPromise;
  const currentAttempt = initializationAttempt;

  let timeoutId: ReturnType<typeof setTimeout> | undefined;

  try {
    await Promise.race([
      currentPromise,
      new Promise<never>((_, reject) => {
        timeoutId = setTimeout(() => {
          reject(
            new AdminLiffAuthError(
              "LINEとの接続に時間がかかっています。もう一度お試しください。",
              "INITIALIZATION_TIMEOUT"
            )
          );
        }, INITIALIZATION_TIMEOUT_MS);
      }),
    ]);
  } catch (error) {
    if (
      initializationPromise === currentPromise &&
      initializationAttempt === currentAttempt
    ) {
      initializationPromise = null;
      initializationPath = null;
      initializationAttempt++;
    }

    if (error instanceof AdminLiffAuthError) {
      throw error;
    }

    throw new AdminLiffAuthError(
      "LINEの初期化に失敗しました。もう一度お試しください。",
      "INITIALIZATION_FAILED"
    );
  } finally {
    if (timeoutId) {
      clearTimeout(timeoutId);
    }
  }
}

export async function getAdminLiffIdToken(): Promise<string> {
  await initializeLiff();

  if (!liff.isLoggedIn()) {
    if (!liff.isInClient()) {
      liff.login({
        redirectUri: window.location.href,
      });
    }

    throw new AdminLiffAuthError(
      "LINEログインが必要です。LINEアプリから管理者画面を開き直してください。",
      "LOGIN_REQUIRED"
    );
  }

  const idToken = liff.getIDToken();

  if (!idToken) {
    throw new AdminLiffAuthError(
      "LINEの本人確認情報を取得できません。LINEアプリから管理者画面を開き直してください。",
      "ID_TOKEN_MISSING"
    );
  }

  return idToken;
}

export async function getAdminAuthorizationHeaders(): Promise<
  Record<string, string>
> {
  const idToken = await getAdminLiffIdToken();

  return {
    Authorization: `Bearer ${idToken}`,
  };
}

export function recoverAdminLiffAfterUnauthorized(): boolean {
  try {
    if (sessionStorage.getItem(REAUTH_STORAGE_KEY) === "1") {
      sessionStorage.removeItem(REAUTH_STORAGE_KEY);
      return false;
    }

    sessionStorage.setItem(REAUTH_STORAGE_KEY, "1");
  } catch {
    return false;
  }

  window.location.reload();
  return true;
}

export function clearAdminLiffUnauthorizedRecovery(): void {
  try {
    sessionStorage.removeItem(REAUTH_STORAGE_KEY);
  } catch {
    // sessionStorageが使えない場合は何もしない
  }
}
