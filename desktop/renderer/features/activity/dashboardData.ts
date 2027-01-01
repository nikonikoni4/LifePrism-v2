import { activityPages, bounds, dateKey, parseLocalDate } from './data';
import { asLog, overlap, type ActivityLogItem } from './timelineModel';

export function shiftDay(day: string, offset: number) {
  const date = parseLocalDate(day);
  date.setDate(date.getDate() + offset);
  return dateKey(date);
}

export function historyDays(day: string, today?: string) {
  // Keep the selected day centred when possible. At the recent end, show 30 real dates.
  const end = shiftDay(day, 14);
  const last = today && end > today ? today : end;
  return Array.from({ length: 30 }, (_, i) => shiftDay(last, i - 29));
}

// Keep only totals in the trend cache. Titles and application names are needed for the selected day only.
export async function loadTrend(first: string, last: string, signal: AbortSignal) {
  const totals: Record<string, Record<string, number>> = {};
  if (first > last) return totals;
  for await (const page of activityPages(first, last, signal)) {
    for (const entry of page) {
      const log = asLog(entry);
      let day = dateKey(new Date(log.start));
      if (day < first) day = first;
      while (day <= last) {
        const { start, end } = bounds(day);
        if (start >= log.end) break;
        const seconds = overlap(log, start, end);
        const values = (totals[day] ??= {});
        for (const id of ['total', log.category_id, log.subcategory_id]) {
          if (id) values[id] = (values[id] ?? 0) + seconds;
        }
        day = shiftDay(day, 1);
      }
    }
  }
  return totals;
}

export function dayStats(day: string, logs: ActivityLogItem[], filter: string) {
  const { start, end } = bounds(day);
  const apps = new Map<string, number>();
  const titles = new Map<string, number>();
  let active = 0;
  let filtered = 0;
  for (const log of logs) {
    const seconds = overlap(log, start, end);
    if (!seconds) continue;
    active += seconds;
    if (!filter || log.category_id === filter || log.subcategory_id === filter) filtered += seconds;
    apps.set(log.app, (apps.get(log.app) ?? 0) + seconds);
    if (log.title) titles.set(log.title, (titles.get(log.title) ?? 0) + seconds);
  }
  function rank(values: Map<string, number>) {
    return Array.from(values, ([name, seconds]) => ({
      name,
      seconds,
      percent: Math.round((seconds / active) * 1000) / 10,
    }))
      .sort((a, b) => b.seconds - a.seconds)
      .slice(0, 5);
  }
  return { filtered, apps: rank(apps), titles: rank(titles) };
}
