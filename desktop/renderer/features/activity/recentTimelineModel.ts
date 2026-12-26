import type { TimeBlockDto } from '@bridge/timeBlocks';
import { disabledColor, softenColor } from './colors';
import { bounds, type TreeItem } from './data';
import { hourAt, overlap, type ActivityLogItem } from './timelineModel';

export const DEFAULT_HOME_TIMELINE_HOURS = 4;
export const HOME_TIMELINE_MAX_CATEGORIES = 3;

export interface HomeTimelineWindow {
  startHour: number;
  endHour: number;
  hourCount: number;
  nowMinutesOfDay: number;
  nowHourFloat: number;
  subtitle: string;
  nowLabel: string;
}

export interface HomeTimelineBlockSlice {
  id: string;
  content: string;
  color: string;
  visibleStartHour: number;
  visibleEndHour: number;
  clippedTop: boolean;
  clippedBottom: boolean;
  lane: number;
  laneCount: number;
}

export interface HomeTimelinePcCategoryBar {
  id: string;
  name: string;
  softColor: string;
  durationSec: number;
  pct: number;
}

export interface HomeTimelinePcHourRow {
  hour: number;
  categories: HomeTimelinePcCategoryBar[];
  usedSec: number;
  emptyPct: number;
}

export interface HomeTimelineSnapshot {
  window: HomeTimelineWindow;
  timeBlocks: HomeTimelineBlockSlice[];
  pcHours: HomeTimelinePcHourRow[];
  hasVisibleTimeBlocks: boolean;
  hasVisiblePcActivity: boolean;
  isEmpty: boolean;
}

function pad2(n: number): string {
  return String(Math.floor(n)).padStart(2, '0');
}

export function resolveHomeTimelineWindow(
  now: Date = new Date(),
  windowHours: number = DEFAULT_HOME_TIMELINE_HOURS,
): HomeTimelineWindow {
  const clampedHours = Math.max(1, Math.min(24, Math.floor(windowHours)));
  const hour = Math.max(0, Math.min(23, now.getHours()));
  const minute = Math.max(0, Math.min(59, now.getMinutes()));
  const endHour = Math.min(24, hour + 1);
  const startHour = Math.max(0, endHour - clampedHours);
  const hourCount = Math.max(1, endHour - startHour);
  const nowMinutesOfDay = hour * 60 + minute;
  const nowLabel = `${pad2(hour)}:${pad2(minute)}`;
  const subtitle = `${pad2(startHour)}:00 – ${nowLabel}`;
  return {
    startHour,
    endHour,
    hourCount,
    nowMinutesOfDay,
    nowHourFloat: nowMinutesOfDay / 60,
    subtitle,
    nowLabel,
  };
}

export function shouldShowHourTick(
  hour: number,
  window: HomeTimelineWindow,
  hourHeight: number,
): boolean {
  if (hourHeight <= 0) return true;
  const idx = hour - window.startHour;
  const totalHeight = window.hourCount * hourHeight;
  const tickTop = idx <= 0 ? 4 : idx >= window.hourCount ? totalHeight - 11 : idx * hourHeight - 5;
  const nowY = Math.max(0, Math.min(totalHeight, (window.nowHourFloat - window.startHour) * hourHeight));
  return Math.abs(tickTop - (nowY - 5)) >= 11;
}

export function sliceHomeTimeBlocks(
  blocks: readonly TimeBlockDto[],
  day: string,
  window: HomeTimelineWindow,
): HomeTimelineBlockSlice[] {
  const { start: dayStart, end: dayEnd } = bounds(day);
  const winStart = window.startHour;
  const winEnd = Math.min(window.endHour, window.nowHourFloat);
  if (winEnd <= winStart) return [];

  interface Candidate {
    block: TimeBlockDto;
    visStart: number;
    visEnd: number;
    clippedTop: boolean;
    clippedBottom: boolean;
  }

  const candidates: Candidate[] = [];
  for (const block of blocks) {
    const s = Date.parse(block.started_at);
    const e = Date.parse(block.ended_at);
    if (Number.isNaN(s) || Number.isNaN(e)) continue;
    const cStart = Math.max(dayStart, s);
    const cEnd = Math.min(dayEnd, e);
    if (cEnd <= cStart) continue;

    const startHour = localClockHour(cStart, dayStart, dayEnd);
    const endHour = localClockHour(cEnd, dayStart, dayEnd);
    const visStart = Math.max(winStart, startHour);
    const visEnd = Math.min(winEnd, endHour);
    if (visEnd <= visStart) continue;

    candidates.push({
      block,
      visStart,
      visEnd,
      clippedTop: startHour < winStart - 1e-6,
      clippedBottom: endHour > winEnd + 1e-6,
    });
  }

  candidates.sort((a, b) => {
    if (a.visStart !== b.visStart) return a.visStart - b.visStart;
    if (a.visEnd !== b.visEnd) return b.visEnd - a.visEnd;
    return a.block.id < b.block.id ? -1 : a.block.id > b.block.id ? 1 : 0;
  });

  const clusters: Array<{ items: Candidate[]; maxEnd: number }> = [];
  for (const item of candidates) {
    const last = clusters.at(-1);
    if (last && item.visStart < last.maxEnd - 1e-6) {
      last.items.push(item);
      last.maxEnd = Math.max(last.maxEnd, item.visEnd);
    } else {
      clusters.push({ items: [item], maxEnd: item.visEnd });
    }
  }

  const out: HomeTimelineBlockSlice[] = [];
  for (const cluster of clusters) {
    const laneEnds: number[] = [];
    const placed: Array<{ item: Candidate; lane: number }> = [];
    for (const item of cluster.items) {
      let lane = laneEnds.findIndex((end) => end <= item.visStart + 1e-6);
      if (lane === -1) {
        lane = laneEnds.length;
        laneEnds.push(item.visEnd);
      } else {
        laneEnds[lane] = item.visEnd;
      }
      placed.push({ item, lane });
    }
    const laneCount = Math.max(1, laneEnds.length);
    for (const entry of placed) {
      out.push({
        id: entry.item.block.id,
        content: entry.item.block.content,
        color: entry.item.block.color,
        visibleStartHour: entry.item.visStart,
        visibleEndHour: entry.item.visEnd,
        clippedTop: entry.item.clippedTop,
        clippedBottom: entry.item.clippedBottom,
        lane: entry.lane,
        laneCount,
      });
    }
  }
  return out;
}

/** Map an instant to the civil clock shown on the day axis.
 * The interval is still clipped with epoch milliseconds, so DST changes do not
 * make a block cross the wrong day or change its actual inclusion.
 */
function localClockHour(timestamp: number, dayStart: number, dayEnd: number): number {
  if (timestamp <= dayStart) return 0;
  if (timestamp >= dayEnd) return 24;
  const value = new Date(timestamp);
  return value.getHours() + value.getMinutes() / 60 + value.getSeconds() / 3600
    + value.getMilliseconds() / 3_600_000;
}

export function sliceHomePcActivity(
  logs: readonly ActivityLogItem[],
  categories: readonly TreeItem[],
  day: string,
  window: HomeTimelineWindow,
  maxCategories: number = HOME_TIMELINE_MAX_CATEGORIES,
): HomeTimelinePcHourRow[] {
  const lookup = new Map(categories.flatMap((c) => [c, ...c.subcategories]).map((c) => [c.id, c]));
  const maxVisible = Math.max(1, maxCategories);
  const nowLimitMs = hourAt(day, 0) + window.nowMinutesOfDay * 60 * 1000;
  const rows: HomeTimelinePcHourRow[] = [];

  for (let hour = window.startHour; hour < window.endHour; hour++) {
    const startMs = hourAt(day, hour);
    const fullEndMs = hourAt(day, hour + 1);
    const endMs = Math.min(fullEndMs, nowLimitMs);
    const totals = new Map<string, number>();

    if (endMs > startMs) {
      for (const log of logs) {
        const sec = overlap(log, startMs, endMs);
        if (sec <= 0) continue;
        const key = log.category_id ?? '';
        totals.set(key, (totals.get(key) ?? 0) + sec);
      }
    }

    const usedSec = Array.from(totals.values()).reduce((sum, v) => sum + v, 0);
    const spanSec = Math.max((fullEndMs - startMs) / 1000, 1);
    const capacity = Math.max(usedSec, spanSec);

    const sorted: HomeTimelinePcCategoryBar[] = Array.from(totals, ([id, durationSec]) => {
      const cat = id ? lookup.get(id) : undefined;
      const softColor = cat
        ? !cat.enabled || cat.color === disabledColor
          ? disabledColor
          : softenColor(cat.color, 'thumbnail')
        : softenColor('#9CA3AF', 'thumbnail');
      return {
        id: id || '__uncat__',
        name: cat?.name ?? '未分类',
        softColor,
        durationSec,
        pct: (100 * durationSec) / capacity,
      };
    }).sort((a, b) => {
      if (a.durationSec !== b.durationSec) return b.durationSec - a.durationSec;
      return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
    });

    const displayCats = sorted.slice(0, maxVisible);
    const overflow = sorted.slice(maxVisible);
    if (overflow.length > 0) {
      const otherSec = overflow.reduce((sum, item) => sum + item.durationSec, 0);
      const otherPct = overflow.reduce((sum, item) => sum + item.pct, 0);
      displayCats.push({
        id: '__other__',
        name: '其他',
        softColor: overflow[0]?.softColor ?? softenColor('#9CA3AF', 'thumbnail'),
        durationSec: otherSec,
        pct: otherPct,
      });
    }

    rows.push({
      hour,
      categories: displayCats,
      usedSec,
      emptyPct: Math.max(0, 100 * (1 - usedSec / capacity)),
    });
  }

  return rows;
}

export function buildHomeTimelineSnapshot(params: {
  timeBlocks: readonly TimeBlockDto[];
  logs: readonly ActivityLogItem[];
  categories: readonly TreeItem[];
  day: string;
  now?: Date;
  windowHours?: number;
  maxCategories?: number;
}): HomeTimelineSnapshot {
  const window = resolveHomeTimelineWindow(
    params.now ?? new Date(),
    params.windowHours ?? DEFAULT_HOME_TIMELINE_HOURS,
  );
  const timeBlocks = sliceHomeTimeBlocks(params.timeBlocks, params.day, window);
  const pcHours = sliceHomePcActivity(
    params.logs,
    params.categories,
    params.day,
    window,
    params.maxCategories ?? HOME_TIMELINE_MAX_CATEGORIES,
  );
  const hasVisibleTimeBlocks = timeBlocks.length > 0;
  const hasVisiblePcActivity = pcHours.some((row) => row.usedSec > 0);
  return {
    window,
    timeBlocks,
    pcHours,
    hasVisibleTimeBlocks,
    hasVisiblePcActivity,
    isEmpty: !hasVisibleTimeBlocks && !hasVisiblePcActivity,
  };
}
