type HomeRole = "performer" | "facility";

type HomeSession<T> = {
  token: string;
  profile: T;
  coinBalance: number | null;
};

const sessions = new Map<HomeRole, HomeSession<unknown>>();

export function getHomeSession<T>(
  role: HomeRole,
  token: string
): HomeSession<T> | null {
  const session = sessions.get(role);
  if (!session || session.token !== token) return null;
  return session as HomeSession<T>;
}

export function setHomeSession<T>(
  role: HomeRole,
  token: string,
  profile: T,
  coinBalance: number | null
): void {
  sessions.set(role, { token, profile, coinBalance });
}

export function updateHomeCoinBalance(
  role: HomeRole,
  token: string,
  coinBalance: number
): void {
  const session = sessions.get(role);
  if (session?.token === token) {
    session.coinBalance = coinBalance;
  }
}