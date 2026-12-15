import type { MoodEntryDto } from '@bridge/types';

export type MoodChartScale = 'week' | 'month' | 'year';

export interface ChartTick {
  ts: number;
  label: string;
}

export interface ChartTimeWindow {
  startDate: Date;
  endDate: Date;
  ticks: ChartTick[];
  totalDays: number;
}

export interface TagStatItem {
  name: string;
  count: number;
}

export function formatLocalDateKey(date: Date): string {
  const y = date.getFullYear();
  const m = String(date.getMonth() + 1).padStart(2, '0');
  const d = String(date.getDate()).padStart(2, '0');
  return `${y}-${m}-${d}`;
}

export function isoToLocalDateKey(isoUtc: string): string {
  const dt = new Date(isoUtc);
  if (Number.isNaN(dt.getTime())) return '';
  return formatLocalDateKey(dt);
}

export function toDateTimeLocalInputValue(isoUtc?: string): string {
  const dt = isoUtc ? new Date(isoUtc) : new Date();
  const valid = Number.isNaN(dt.getTime()) ? new Date() : dt;
  const y = valid.getFullYear();
  const m = String(valid.getMonth() + 1).padStart(2, '0');
  const d = String(valid.getDate()).padStart(2, '0');
  const hh = String(valid.getHours()).padStart(2, '0');
  const mm = String(valid.getMinutes()).padStart(2, '0');
  return `${y}-${m}-${d}T${hh}:${mm}`;
}

export function dateTimeLocalInputToIso(raw: string): string | null {
  if (!raw.trim()) return null;
  const dt = new Date(raw);
  if (Number.isNaN(dt.getTime())) return null;
  return dt.toISOString();
}

export function formatShortDateRange(start: Date, end: Date): string {
  const fmt = (d: Date) => `${d.getFullYear()}/${d.getMonth() + 1}/${d.getDate()}`;
  return `${fmt(start)} — ${fmt(end)}`;
}

export function shiftChartAnchor(anchor: Date, scale: MoodChartScale, delta: -1 | 1): Date {
  const next = new Date(anchor.getFullYear(), anchor.getMonth(), anchor.getDate());
  if (scale === 'week') {
    next.setDate(next.getDate() + delta * 7);
  } else if (scale === 'month') {
    next.setMonth(next.getMonth() + delta, 1);
  } else {
    next.setFullYear(next.getFullYear() + delta, 0, 1);
  }
  return next;
}

const WEEKDAY_LABELS = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];

export function computeChartWindow(scale: MoodChartScale, anchorDate: Date): ChartTimeWindow {
  const anchor = new Date(anchorDate.getFullYear(), anchorDate.getMonth(), anchorDate.getDate());
  let startDate: Date;
  let endDate: Date;
  const ticks: ChartTick[] = [];
  let totalDays: number;

  if (scale === 'week') {
    const day = anchor.getDay(); // 0 = Sun
    const diff = anchor.getDate() - day + (day === 0 ? -6 : 1);
    startDate = new Date(anchor.getFullYear(), anchor.getMonth(), diff, 0, 0, 0, 0);
    endDate = new Date(startDate);
    endDate.setDate(startDate.getDate() + 6);
    endDate.setHours(23, 59, 59, 999);
    totalDays = 7;

    for (let i = 0; i < 7; i++) {
      const t = new Date(startDate);
      t.setDate(startDate.getDate() + i);
      ticks.push({
        ts: t.getTime(),
        label: WEEKDAY_LABELS[i] ?? `${t.getMonth() + 1}/${t.getDate()}`,
      });
    }
  } else if (scale === 'month') {
    startDate = new Date(anchor.getFullYear(), anchor.getMonth(), 1, 0, 0, 0, 0);
    endDate = new Date(anchor.getFullYear(), anchor.getMonth() + 1, 0, 23, 59, 59, 999);
    totalDays = endDate.getDate();

    const step = 6;
    for (let dayNum = 1; dayNum <= totalDays; dayNum += step) {
      const t = new Date(anchor.getFullYear(), anchor.getMonth(), dayNum, 0, 0, 0, 0);
      ticks.push({
        ts: t.getTime(),
        label: `${t.getMonth() + 1}/${t.getDate()}`,
      });
    }
    const lastTickDay = ticks.length > 0 ? new Date(ticks[ticks.length - 1]!.ts).getDate() : 0;
    if (lastTickDay !== totalDays) {
      const lastDay = new Date(anchor.getFullYear(), anchor.getMonth(), totalDays, 0, 0, 0, 0);
      if (totalDays - lastTickDay <= 2 && ticks.length > 1) {
        ticks[ticks.length - 1] = {
          ts: lastDay.getTime(),
          label: `${lastDay.getMonth() + 1}/${lastDay.getDate()}`,
        };
      } else {
        ticks.push({
          ts: lastDay.getTime(),
          label: `${lastDay.getMonth() + 1}/${lastDay.getDate()}`,
        });
      }
    }
  } else {
    startDate = new Date(anchor.getFullYear(), 0, 1, 0, 0, 0, 0);
    endDate = new Date(anchor.getFullYear(), 11, 31, 23, 59, 59, 999);
    totalDays = Math.round((endDate.getTime() - startDate.getTime()) / 86_400_000) + 1;

    for (let month = 0; month < 12; month++) {
      const t = new Date(anchor.getFullYear(), month, 1, 0, 0, 0, 0);
      ticks.push({
        ts: t.getTime(),
        label: `${month + 1}月`,
      });
    }
  }

  return { startDate, endDate, ticks, totalDays };
}

/**
 * Compute X coordinate cleanly within [paddingLeft, width - paddingRight].
 * Uses continuous sub-day progress for mood points so multiple entries on the same day
 * are visibly separated and individually clickable (fixes old stacked-dot overlap bug).
 */
export function computeChartX(
  ts: number,
  window: ChartTimeWindow,
  scale: MoodChartScale,
  width: number,
  paddingLeft: number,
  paddingRight: number,
  exactSubDay: boolean,
): number {
  const usableWidth = Math.max(1, width - paddingLeft - paddingRight);
  const startMs = window.startDate.getTime();
  const endMs = window.endDate.getTime();

  if (scale === 'year') {
    const range = Math.max(1, endMs - startMs);
    const clamped = Math.max(startMs, Math.min(endMs, ts));
    return paddingLeft + ((clamped - startMs) / range) * usableWidth;
  }

  const dt = new Date(ts);
  const dayStart = new Date(dt.getFullYear(), dt.getMonth(), dt.getDate()).getTime();
  const dayIdx = Math.round((dayStart - startMs) / 86_400_000);
  const subDay = exactSubDay ? (dt.getHours() * 60 + dt.getMinutes()) / 1440 : 0;

  // Map day indices 0..(totalDays-1) edge-to-edge so ticks & dots stay perfectly aligned.
  const denom = Math.max(1, window.totalDays - 1);
  const pos = Math.max(0, Math.min(denom, dayIdx + (exactSubDay ? (subDay - 0.5) * 0.45 : 0)));
  return paddingLeft + (pos / denom) * usableWidth;
}

/** Strictly mood-internal frequency statistics (no external Life Factors coupling). */
export function computeMoodTagStats(
  entries: readonly MoodEntryDto[],
  kind: 'words' | 'factors',
): TagStatItem[] {
  const counts = new Map<string, number>();
  for (const entry of entries) {
    const list = kind === 'words' ? entry.mood_words : entry.factors;
    for (const tag of list) {
      counts.set(tag, (counts.get(tag) ?? 0) + 1);
    }
  }
  return Array.from(counts.entries())
    .map(([name, count]) => ({ name, count }))
    .sort((a, b) => b.count - a.count || a.name.localeCompare(b.name, 'zh-CN'));
}
