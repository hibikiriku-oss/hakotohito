"use client";

import { useEffect, useMemo, useState } from "react";
import { useRouter } from "next/navigation";
import liff from "@line/liff";

type LiveEvent = {
  id: string; title: string; area: string; venue: string | null; event_date: string;
  start_time: string; end_time: string | null; capacity: number; participant_count: number;
  status: string; is_mine: boolean; has_joined: boolean; has_participated: boolean;
  participation_status: string | null; application_deadline: string;
  performers: { name: string | null; users?: { display_name: string | null } | null } | null;
};
type Match = {
  id: string; status: string; performance_status: string; matched_at: string;
  band: { name: string } | null;
  performance_requests: { id: string; title: string; performance_date: string; start_time: string;
    end_time: string; area: string | null; venue_address: string | null; status: string;
    facilities: { name: string | null } | null } | null;
};
type Tab = "upcoming" | "past" | "cancelled";
const dateKey = () => new Date().toLocaleDateString("en-CA", { timeZone: "Asia/Tokyo" });
const formatDate = (v: string) => new Date(`${v}T00:00:00+09:00`).toLocaleDateString("ja-JP", { year: "numeric", month: "long", day: "numeric", weekday: "short", timeZone: "Asia/Tokyo" });

export default function PerformerMyEventsPage() {
  const router = useRouter();
  const [events, setEvents] = useState<LiveEvent[]>([]);
  const [matches, setMatches] = useState<Match[]>([]);
  const [tab, setTab] = useState<Tab>("upcoming");
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");

  useEffect(() => {
    let alive = true;
    (async () => {
      try {
        const liffId = process.env.NEXT_PUBLIC_LIFF_ID;
        if (!liffId) throw new Error("LINEログインの設定がありません。");
        await liff.init({ liffId, withLoginOnExternalBrowser: true });
        if (!liff.isLoggedIn()) { liff.login(); return; }
        const idToken = liff.getIDToken();
        const accessToken = liff.getAccessToken();
        if (!idToken || !accessToken) throw new Error("LINEの本人確認情報を取得できません。再ログインしてください。");
        const [liveResponse, matchResponse] = await Promise.all([
          fetch("/api/live-events?scope=personal", { headers: { Authorization: `Bearer ${idToken}` }, cache: "no-store" }),
          fetch("/api/performer/matches", { headers: { Authorization: `Bearer ${accessToken}` }, cache: "no-store" }),
        ]);
        const [liveData, matchData] = await Promise.all([liveResponse.json(), matchResponse.json()]);
        if (!liveResponse.ok) throw new Error(liveData.error || "ライブ履歴を取得できません。");
        if (!matchResponse.ok) throw new Error(matchData.error || "演奏予定を取得できません。");
        if (alive) { setEvents(Array.isArray(liveData.events) ? liveData.events : []); setMatches(Array.isArray(matchData.matches) ? matchData.matches : []); }
      } catch (e) { if (alive) setError(e instanceof Error ? e.message : "一覧を取得できませんでした。"); }
      finally { if (alive) setLoading(false); }
    })();
    return () => { alive = false; };
  }, []);

  const visibleEvents = useMemo(() => events.filter(e => {
    if (tab === "cancelled") return e.status === "cancelled" || e.participation_status === "cancelled";
    if (e.status === "cancelled" || e.participation_status === "cancelled") return false;
    return tab === "upcoming" ? e.event_date >= dateKey() : e.event_date < dateKey();
  }), [events, tab]);
  const visibleMatches = useMemo(() => matches.filter(m => {
    const r = m.performance_requests;
    const cancelled = m.status === "cancelled" || m.performance_status === "cancelled";
    if (tab === "cancelled") return cancelled;
    if (cancelled) return false;
    if (m.performance_status === "completed") return tab === "past";
    return tab === "upcoming" ? !!r && r.performance_date >= dateKey() : !!r && r.performance_date < dateKey();
  }), [matches, tab]);

  return <main className="mx-auto min-h-screen max-w-3xl px-4 py-6 text-gray-900">
    <button onClick={() => router.push("/performer/home")} className="mb-3 text-sm text-blue-700">← ホームへ戻る</button>
    <h1 className="text-2xl font-bold">🎪 自分のイベント一覧</h1>
    <p className="mt-1 text-sm text-gray-600">主催・参加したライブと、成立した演奏予定をまとめて確認できます。</p>
    <div className="mt-5 grid grid-cols-3 gap-2" role="tablist" aria-label="イベントの期間">
      {([ ["upcoming", "これから"], ["past", "過去"], ["cancelled", "キャンセル"] ] as const).map(([value, label]) => <button key={value} role="tab" aria-selected={tab === value} onClick={() => setTab(value)} className={`rounded-xl border px-2 py-3 text-sm font-semibold ${tab === value ? "border-blue-700 bg-blue-700 text-white" : "border-gray-200 bg-white text-gray-700"}`}>{label}</button>)}
    </div>
    {error && <p role="alert" className="mt-4 rounded-xl bg-red-50 p-3 text-sm text-red-700">{error}</p>}
    {loading ? <p className="py-12 text-center text-gray-500">読み込み中…</p> : <>
      <section className="mt-6">
        <div className="mb-3 flex items-center justify-between"><h2 className="text-lg font-bold">🎤 ライブ募集</h2><button onClick={() => router.push("/performer/live-events")} className="text-sm text-blue-700">募集を探す →</button></div>
        {visibleEvents.length === 0 ? <p className="rounded-xl bg-gray-50 p-4 text-sm text-gray-500">該当するライブはありません。</p> : <div className="space-y-3">{visibleEvents.map(e => <article key={e.id} className="rounded-2xl border border-gray-200 p-4">
          <div className="flex items-start justify-between gap-2"><h3 className="font-bold">{e.title}</h3><span className="shrink-0 rounded-full bg-gray-100 px-2 py-1 text-xs">{e.status === "cancelled" ? "中止" : e.participation_status === "cancelled" ? "参加取消" : e.is_mine ? "主催" : "参加"}</span></div>
          <p className="mt-2 text-sm">{formatDate(e.event_date)} {e.start_time.slice(0,5)}{e.end_time ? `〜${e.end_time.slice(0,5)}` : "〜"}</p>
          <p className="mt-1 text-sm text-gray-600">📍 {e.area}{e.venue ? ` / ${e.venue}` : ""}</p>
          <p className="mt-1 text-xs text-gray-500">主催：{e.performers?.name || e.performers?.users?.display_name || "演奏者"} ・ 参加 {e.participant_count}/{e.capacity}人</p>
        </article>)}</div>}
      </section>
      <section className="mt-8">
        <div className="mb-3 flex items-center justify-between"><h2 className="text-lg font-bold">🎵 成立した演奏予定</h2><button onClick={() => router.push("/performer/matches")} className="text-sm text-blue-700">詳細を見る →</button></div>
        {visibleMatches.length === 0 ? <p className="rounded-xl bg-gray-50 p-4 text-sm text-gray-500">該当する演奏予定はありません。</p> : <div className="space-y-3">{visibleMatches.map(m => { const r = m.performance_requests; if (!r) return null; const cancelled = m.status === "cancelled" || m.performance_status === "cancelled"; return <article key={m.id} className="rounded-2xl border border-gray-200 p-4"><div className="flex items-start justify-between gap-2"><h3 className="font-bold">{r.title}</h3><span className="shrink-0 rounded-full bg-gray-100 px-2 py-1 text-xs">{cancelled ? "キャンセル" : m.performance_status === "completed" ? "完了" : "予定"}</span></div><p className="mt-2 text-sm">{formatDate(r.performance_date)} {r.start_time.slice(0,5)}〜{r.end_time.slice(0,5)}</p><p className="mt-1 text-sm text-gray-600">📍 {r.area || "場所未設定"}{r.venue_address ? ` / ${r.venue_address}` : ""}</p><p className="mt-1 text-xs text-gray-500">依頼元：{r.facilities?.name || "施設"}{m.band?.name ? ` ・ ${m.band.name}` : ""}</p><button onClick={() => router.push(`/performer/matches/${m.id}`)} className="mt-3 text-sm font-semibold text-blue-700">詳細を確認 →</button></article>; })}</div>}
      </section>
    </>}
  </main>;
}
