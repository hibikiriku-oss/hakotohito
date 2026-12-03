"use client";

import { useEffect, useMemo, useState } from "react";
import { useRouter } from "next/navigation";
import liff from "@line/liff";
import { LESSON_FEATURE_ENABLED } from "@/lib/feature-flags";
import LessonFeatureNotice from "@/components/LessonFeatureNotice";

const weekdays = ["日", "月", "火", "水", "木", "金", "土"];
const inputClass = "w-full rounded-xl border border-gray-200 bg-white px-3 py-3 text-gray-900";

type Series = { id: string; title: string; created_at: string; lesson_offer_series_items?: Array<{ id: string; lesson_date: string; lesson_offers?: { id: string; status: string; lesson_fee: number; capacity: number; start_time: string; end_time: string } | null }> };

function buildDates(start: string, weeks: number, selectedDays: number[]) {
  if (!start || !selectedDays.length) return [] as string[];
  const base = new Date(`${start}T00:00:00`);
  const result: string[] = [];
  for (let offset = 0; offset < weeks * 7; offset += 1) {
    const day = new Date(base);
    day.setDate(base.getDate() + offset);
    if (selectedDays.includes(day.getDay())) result.push(`${day.getFullYear()}-${String(day.getMonth() + 1).padStart(2, "0")}-${String(day.getDate()).padStart(2, "0")}`);
  }
  return result;
}

export default function RecurringLessonPage() {
  const router = useRouter();
  const [token, setToken] = useState("");
  const [title, setTitle] = useState("");
  const [description, setDescription] = useState("");
  const [area, setArea] = useState("");
  const [address, setAddress] = useState("");
  const [startDate, setStartDate] = useState("");
  const [weeks, setWeeks] = useState(4);
  const [days, setDays] = useState<number[]>([]);
  const [startTime, setStartTime] = useState("10:00");
  const [endTime, setEndTime] = useState("11:00");
  const [fee, setFee] = useState("0");
  const [capacity, setCapacity] = useState("1");
  const [levels, setLevels] = useState(["初心者", "アマ", "プロ"]);
  const [instrumentsText, setInstrumentsText] = useState("");
  const [genresText, setGenresText] = useState("");
  const [series, setSeries] = useState<Series[]>([]);
  const [loading, setLoading] = useState(false);
  const [message, setMessage] = useState("");
  const dates = useMemo(() => buildDates(startDate, weeks, days), [startDate, weeks, days]);

  useEffect(() => {
    let active = true;
    (async () => {
      try {
        if (!process.env.NEXT_PUBLIC_LIFF_ID) throw new Error("LIFF設定がありません。");
        await liff.init({ liffId: process.env.NEXT_PUBLIC_LIFF_ID, withLoginOnExternalBrowser: true });
        if (!liff.isLoggedIn()) { liff.login(); return; }
        const idToken = liff.getIDToken();
        if (!idToken) throw new Error("LINE本人確認情報を取得できません。");
        if (active) setToken(idToken);
        const response = await fetch("/api/recurring-lessons", { headers: { Authorization: `Bearer ${idToken}` }, cache: "no-store" });
        const data = await response.json();
        if (!response.ok) throw new Error(data.error || "定期レッスンを読み込めませんでした。");
        if (active) setSeries(data.series || []);
      } catch (error) { if (active) setMessage(error instanceof Error ? error.message : "読み込みに失敗しました。"); }
    })();
    return () => { active = false; };
  }, []);

  function toggleDay(day: number) { setDays((current) => current.includes(day) ? current.filter((v) => v !== day) : [...current, day].sort()); }
  function toggleLevel(level: string) { setLevels((current) => current.includes(level) ? current.filter((v) => v !== level) : [...current, level]); }

  async function submit(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault(); setMessage("");
    if (!token) { setMessage("LINEの本人確認が完了していません。"); return; }
    if (dates.length < 2 || dates.length > 16) { setMessage("選択した曜日と期間で作成される開催日が2〜16日になるよう調整してください。"); return; }
    if (!levels.length) { setMessage("対象ランクを1つ以上選択してください。"); return; }
    setLoading(true);
    try {
      const response = await fetch("/api/recurring-lessons", { method: "POST", headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` }, body: JSON.stringify({ title, description, area, address, dates, startTime, endTime, lessonFee: Number(fee), capacity: Number(capacity), targetLevels: levels, instruments: instrumentsText.split(/[、,]/).map((v) => v.trim()).filter(Boolean), genres: genresText.split(/[、,]/).map((v) => v.trim()).filter(Boolean) }) });
      const data = await response.json();
      if (!response.ok || !data.success) throw new Error(data.error || "登録できませんでした。");
      setMessage(`${data.createdCount}回分のレッスン募集を登録しました。各開催日は通常のレッスン募集として個別に応募・定員管理されます。`);
      const refresh = await fetch("/api/recurring-lessons", { headers: { Authorization: `Bearer ${token}` }, cache: "no-store" });
      const refreshed = await refresh.json(); if (refresh.ok) setSeries(refreshed.series || []);
    } catch (error) { setMessage(error instanceof Error ? error.message : "登録に失敗しました。"); }
    finally { setLoading(false); }
  }

  if (!LESSON_FEATURE_ENABLED) return <LessonFeatureNotice />;
  return <main className="mx-auto max-w-3xl space-y-6 px-4 py-6 text-gray-900">
    <div className="flex items-center justify-between"><button onClick={() => router.push("/performer/lesson")} className="text-sm text-blue-700">← レッスン募集へ戻る</button><h1 className="text-xl font-bold">定期レッスン募集</h1></div>
    <section className="rounded-2xl border border-gray-200 bg-white p-4"><p className="text-sm text-gray-600">曜日と期間を指定すると、開催日ごとに独立した募集をまとめて作成します。応募・定員・成立手数料は各開催日単位で、既存の単発レッスンと同じ仕組みを使います。</p></section>
    <form onSubmit={submit} className="space-y-4 rounded-2xl border border-gray-200 bg-white p-4">
      <label className="block space-y-1"><span className="text-sm font-semibold">レッスン名</span><input className={inputClass} required maxLength={120} value={title} onChange={(e) => setTitle(e.target.value)} /></label>
      <label className="block space-y-1"><span className="text-sm font-semibold">説明</span><textarea className={inputClass} rows={3} value={description} onChange={(e) => setDescription(e.target.value)} /></label>
      <div className="grid grid-cols-2 gap-3"><label className="space-y-1"><span className="text-sm font-semibold">初回開催日</span><input className={inputClass} type="date" required value={startDate} onChange={(e) => setStartDate(e.target.value)} /></label><label className="space-y-1"><span className="text-sm font-semibold">期間</span><select className={inputClass} value={weeks} onChange={(e) => setWeeks(Number(e.target.value))}>{[2,3,4,6,8,12].map((n) => <option key={n} value={n}>{n}週間</option>)}</select></label></div>
      <div><p className="mb-2 text-sm font-semibold">開催曜日</p><div className="flex flex-wrap gap-2">{weekdays.map((day, index) => <button type="button" key={day} onClick={() => toggleDay(index)} className={`rounded-full border px-4 py-2 text-sm ${days.includes(index) ? "border-blue-700 bg-blue-700 text-white" : "border-gray-300"}`}>{day}</button>)}</div><p className="mt-2 text-sm text-gray-600">作成予定：{dates.length}回 {dates.length ? `（${dates[0]} 〜 ${dates[dates.length - 1]}）` : ""}</p></div>
      <div className="grid grid-cols-2 gap-3"><label className="space-y-1"><span className="text-sm font-semibold">開始時刻</span><input className={inputClass} type="time" required value={startTime} onChange={(e) => setStartTime(e.target.value)} /></label><label className="space-y-1"><span className="text-sm font-semibold">終了時刻</span><input className={inputClass} type="time" required value={endTime} onChange={(e) => setEndTime(e.target.value)} /></label></div>
      <div className="grid grid-cols-2 gap-3"><label className="space-y-1"><span className="text-sm font-semibold">1回あたりのレッスン料（円）</span><input className={inputClass} type="number" min="0" step="1" required value={fee} onChange={(e) => setFee(e.target.value)} /></label><label className="space-y-1"><span className="text-sm font-semibold">各回の定員</span><input className={inputClass} type="number" min="1" max="100" step="1" required value={capacity} onChange={(e) => setCapacity(e.target.value)} /></label></div>
      <label className="block space-y-1"><span className="text-sm font-semibold">エリア</span><input className={inputClass} value={area} onChange={(e) => setArea(e.target.value)} /></label>
      <label className="block space-y-1"><span className="text-sm font-semibold">住所・会場</span><input className={inputClass} maxLength={500} value={address} onChange={(e) => setAddress(e.target.value)} /></label>
      <label className="block space-y-1"><span className="text-sm font-semibold">楽器（読点・カンマ区切り）</span><input className={inputClass} value={instrumentsText} onChange={(e) => setInstrumentsText(e.target.value)} placeholder="ピアノ、ギター" /></label>
      <label className="block space-y-1"><span className="text-sm font-semibold">ジャンル（読点・カンマ区切り）</span><input className={inputClass} value={genresText} onChange={(e) => setGenresText(e.target.value)} placeholder="ジャズ、ポップス" /></label>
      <div><p className="mb-2 text-sm font-semibold">対象ランク</p><div className="flex flex-wrap gap-4">{["初心者", "アマ", "プロ"].map((level) => <label key={level} className="flex items-center gap-2 text-sm"><input type="checkbox" checked={levels.includes(level)} onChange={() => toggleLevel(level)} />{level}</label>)}</div></div>
      {message && <p role="status" className="rounded-xl bg-gray-100 p-3 text-sm">{message}</p>}
      <button disabled={loading || dates.length < 2 || dates.length > 16} className="w-full rounded-xl bg-blue-700 px-4 py-3 font-semibold text-white disabled:opacity-50">{loading ? "登録中…" : `${dates.length}回分の募集を作成する`}</button>
    </form>
    <section className="space-y-3"><h2 className="text-lg font-bold">作成済みの定期レッスン</h2>{series.length === 0 ? <p className="text-sm text-gray-500">定期レッスンはまだありません。</p> : series.map((item) => <article key={item.id} className="rounded-2xl border border-gray-200 bg-white p-4"><h3 className="font-semibold">{item.title}</h3><p className="mt-1 text-sm text-gray-600">{(item.lesson_offer_series_items || []).map((occurrence) => `${occurrence.lesson_date}（${occurrence.lesson_offers?.status === "open" ? "受付中" : occurrence.lesson_offers?.status === "closed" ? "受付終了" : occurrence.lesson_offers?.status || "状態不明"}）`).join("・")}</p><div className="mt-3 flex flex-wrap gap-2">{(item.lesson_offer_series_items || []).map((occurrence) => occurrence.lesson_offers?.id ? <a key={occurrence.id} href={`/performer/lesson/${occurrence.lesson_offers.id}`} className="rounded-lg border border-gray-300 px-3 py-2 text-sm text-blue-700">{occurrence.lesson_date}の募集を見る</a> : null)}</div></article>)}</section>
  </main>;
}
