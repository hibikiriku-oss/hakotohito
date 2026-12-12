import "server-only";

export type StripeObject = Record<string, unknown>;

export type StripeMode = "test" | "live";

export function getExpectedStripeMode(): StripeMode {
  const expected = process.env.STRIPE_EXPECTED_MODE;
  if (expected !== "test" && expected !== "live") {
    throw new Error("STRIPE_EXPECTED_MODE must be explicitly set to test or live.");
  }
  const vercelEnvironment = process.env.VERCEL_ENV;
  if (vercelEnvironment === "production" && expected !== "live") {
    throw new Error("Vercel Production deployments must use live Stripe mode.");
  }
  if (vercelEnvironment === "preview" && expected !== "test") {
    throw new Error("Vercel Preview deployments must use test Stripe mode.");
  }
  if (expected === "live" && vercelEnvironment !== "production") {
    throw new Error("Live Stripe mode is allowed only in Vercel Production deployments.");
  }
  if (process.env.NODE_ENV === "production" && !vercelEnvironment && expected !== "live") {
    throw new Error("Non-Vercel production deployments must use live Stripe mode.");
  }
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL || "";
  let supabaseProjectRef: string | null = null;
  let supabaseHost = "";
  try {
    const parsed = new URL(supabaseUrl);
    supabaseHost = parsed.hostname.toLowerCase();
    if (supabaseHost.endsWith(".supabase.co")) supabaseProjectRef = supabaseHost.slice(0, -".supabase.co".length);
  } catch {
    throw new Error("NEXT_PUBLIC_SUPABASE_URL is invalid for Stripe mode isolation.");
  }
  const productionProjectRef = process.env.STRIPE_PRODUCTION_SUPABASE_PROJECT_REF || "";
  const testProjectRef = process.env.STRIPE_TEST_SUPABASE_PROJECT_REF || "";
  if (expected === "live") {
    if (!productionProjectRef || !supabaseProjectRef || supabaseProjectRef !== productionProjectRef) {
      throw new Error("Live Stripe mode must be paired with the explicitly configured production Supabase project.");
    }
  } else if (supabaseHost === "localhost" || supabaseHost === "127.0.0.1") {
    // Local Supabase is an isolated test target.
  } else if (!testProjectRef || !productionProjectRef || testProjectRef === productionProjectRef
    || !supabaseProjectRef || supabaseProjectRef !== testProjectRef) {
    throw new Error("Test Stripe mode must use a separately configured test Supabase project, distinct from production.");
  }

  const secret = process.env.STRIPE_SECRET_KEY || "";
  const actual: StripeMode | null = secret.startsWith("sk_test_") || secret.startsWith("rk_test_")
    ? "test"
    : secret.startsWith("sk_live_") || secret.startsWith("rk_live_")
      ? "live"
      : null;
  if (!actual || actual !== expected) {
    throw new Error("Stripe secret key mode does not match STRIPE_EXPECTED_MODE.");
  }
  return expected;
}

export function assertStripeEventMode(livemode: unknown): void {
  const expected = getExpectedStripeMode();
  if (typeof livemode !== "boolean" || livemode !== (expected === "live")) {
    throw new Error("Stripe event livemode does not match the configured Stripe mode.");
  }
}

export function isStripeConfigurationReady(): boolean {
  try {
    getExpectedStripeMode();
    if (!process.env.STRIPE_WEBHOOK_SECRET) return false;
    getAppBaseUrl();
    return true;
  } catch {
    return false;
  }
}

export class StripeRequestError extends Error {
  constructor(message: string, public readonly status: number) {
    super(message);
    this.name = "StripeRequestError";
  }
}

export async function stripeRequest<T extends StripeObject>(
  path: string,
  params: URLSearchParams,
  idempotencyKey?: string,
): Promise<T> {
  const secret = process.env.STRIPE_SECRET_KEY;
  if (!secret) throw new Error("STRIPE_SECRET_KEY が設定されていません。");
  getExpectedStripeMode();

  const response = await fetch(`https://api.stripe.com/v1/${path}`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${secret}`,
      "Content-Type": "application/x-www-form-urlencoded",
      ...(idempotencyKey ? { "Idempotency-Key": idempotencyKey } : {}),
    },
    body: params.toString(),
    cache: "no-store",
  });
  const payload = (await response.json()) as T & {
    error?: {
      type?: string;
      code?: string;
      param?: string;
      message?: string;
    };
  };
  if (!response.ok) {
    // Log only Stripe's structured error diagnostics. Never log request params,
    // authorization headers, client secrets, or Checkout URLs.
    console.error("Stripe API request failed", {
      status: response.status,
      type: typeof payload.error?.type === "string" ? payload.error.type.slice(0, 100) : undefined,
      code: typeof payload.error?.code === "string" ? payload.error.code.slice(0, 100) : undefined,
      param: typeof payload.error?.param === "string" ? payload.error.param.slice(0, 100) : undefined,
      message: typeof payload.error?.message === "string" ? payload.error.message.slice(0, 300) : undefined,
      requestId: response.headers.get("request-id")?.slice(0, 100) ?? undefined,
    });
    throw new StripeRequestError(payload.error?.message || `Stripe API error (${response.status})`, response.status);
  }
  return payload;
}

export function getAppBaseUrl(): string {
  const value = process.env.APP_BASE_URL || process.env.NEXT_PUBLIC_APP_URL;
  if (!value) throw new Error("APP_BASE_URL または NEXT_PUBLIC_APP_URL が必要です。");
  let parsed: URL;
  try { parsed = new URL(value); } catch { throw new Error("APP_BASE_URL must be a valid absolute URL."); }
  const localHttp = process.env.NODE_ENV !== "production"
    && (parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1")
    && parsed.protocol === "http:";
  if ((parsed.protocol !== "https:" && !localHttp) || parsed.username || parsed.password
    || parsed.search || parsed.hash) {
    throw new Error("APP_BASE_URL must use HTTPS and must not contain credentials, query, or fragment.");
  }
  return `${parsed.origin}${parsed.pathname.replace(/\/+$/, "")}`;
}


export async function stripeGet<T extends StripeObject>(path: string): Promise<T> {
  const secret = process.env.STRIPE_SECRET_KEY;
  if (!secret) throw new Error("STRIPE_SECRET_KEY が設定されていません。");
  getExpectedStripeMode();

  const response = await fetch(`https://api.stripe.com/v1/${path}`, {
    method: "GET",
    headers: { Authorization: `Bearer ${secret}` },
    cache: "no-store",
  });
  const payload = (await response.json()) as T & { error?: { message?: string } };
  if (!response.ok) {
    throw new StripeRequestError(payload.error?.message || `Stripe API error (${response.status})`, response.status);
  }
  return payload;
}
