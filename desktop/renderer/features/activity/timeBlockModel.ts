import type { TimeBlockDto } from '@bridge/timeBlocks';
import { bounds, parseLocalDate } from './data';

export interface TimeBlockColorSwatch {
  readonly id: string;
  readonly name: string;
  readonly fill: string;
  readonly accent: string;
  readonly ink: string;
}

export const TIME_BLOCK_PALETTE: readonly TimeBlockColorSwatch[] = [
  { id: 'red', name: '樱桃粉', fill: '#fecaca', accent: '#ef4444', ink: '#7f1d1d' },
  { id: 'orange', name: '暖杏橙', fill: '#fed7aa', accent: '#f97316', ink: '#7c2d12' },
  { id: 'yellow', name: '浅鹅黄', fill: '#fef08a', accent: '#eab308', ink: '#713f12' },
  { id: 'lime', name: '青柠绿', fill: '#d9f99d', accent: '#84cc16', ink: '#365314' },
  { id: 'green', name: '薄荷绿', fill: '#bbf7d0', accent: '#22c55e', ink: '#14532d' },
  { id: 'cyan', name: '晴空青', fill: '#a5f3fc', accent: '#06b6d4', ink: '#164e63' },
  { id: 'blue', name: '淡天蓝', fill: '#bfdbfe', accent: '#3b82f6', ink: '#1e3a8a' },
  { id: 'violet', name: '薰衣草', fill: '#c4b5fd', accent: '#8b5cf6', ink: '#4c1d95' },
  { id: 'fuchsia', name: '丁香紫', fill: '#f5d0fe', accent: '#d946ef', ink: '#701a75' },
  { id: 'pink', name: '蔷薇粉', fill: '#fbcfe8', accent: '#ec4899', ink: '#831843' },
];

export function getRandomTimeBlockColor(): string {
  const index = Math.floor(Math.random() * TIME_BLOCK_PALETTE.length);
  return TIME_BLOCK_PALETTE[index]?.fill ?? TIME_BLOCK_PALETTE[0]!.fill;
}

export function hexToRgba(hex: string, alpha: number): string {
  const match = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex.trim());
  if (!match) return hex;
  const r = parseInt(match[1]!, 16);
  const g = parseInt(match[2]!, 16);
  const b = parseInt(match[3]!, 16);
  return `rgba(${r}, ${g}, ${b}, ${alpha})`;
}

export function snapYToMinutes(
  relativeY: number,
  hourHeight: number,
  stepMinutes = 5,
  maxMinutes = 24 * 60 - stepMinutes,
): number {
  if (hourHeight <= 0) return 0;
  const clampedY = Math.max(0, Math.min(24 * hourHeight, relativeY));
  const rawMins = (clampedY / hourHeight) * 60;
  const snapped = Math.round(rawMins / stepMinutes) * stepMinutes;
  return Math.max(0, Math.min(maxMinutes, snapped));
}

export function resolveTimeBlockSwatch(hex: string): TimeBlockColorSwatch {
  const lower = hex.trim().toLowerCase();
  const match = TIME_BLOCK_PALETTE.find((item) => item.fill === lower);
  if (match) return match;
  return {
    id: 'custom',
    name: lower,
    fill: /^#[0-9a-f]{6}$/.test(lower) ? lower : TIME_BLOCK_PALETTE[0]!.fill,
    accent: '#475569',
    ink: '#1e293b',
  };
}

export interface PositionedTimeBlock {
  block: TimeBlockDto;
  startHour: number;
  endHour: number;
  lane: number;
  laneCount: number;
}

export function layoutTimeBlocksForDay(
  blocks: readonly TimeBlockDto[],
  day: string,
): PositionedTimeBlock[] {
  const { start: dayStart, end: dayEnd } = bounds(day);
  const spanMs = Math.max(dayEnd - dayStart, 1);

  const clipped = blocks
    .map((block) => {
      const s = Date.parse(block.started_at);
      const e = Date.parse(block.ended_at);
      if (Number.isNaN(s) || Number.isNaN(e)) return null;
      const cStart = Math.max(dayStart, s);
      const cEnd = Math.min(dayEnd, e);
      if (cEnd <= cStart) return null;
      return {
        block,
        startHour: ((cStart - dayStart) / spanMs) * 24,
        endHour: ((cEnd - dayStart) / spanMs) * 24,
      };
    })
    .filter((item): item is NonNullable<typeof item> => item !== null)
    .sort((a, b) => a.startHour - b.startHour || b.endHour - a.endHour);

  interface Cluster {
    items: typeof clipped;
    maxEnd: number;
  }
  const clusters: Cluster[] = [];
  for (const item of clipped) {
    const last = clusters.at(-1);
    if (last && item.startHour < last.maxEnd) {
      last.items.push(item);
      last.maxEnd = Math.max(last.maxEnd, item.endHour);
    } else {
      clusters.push({ items: [item], maxEnd: item.endHour });
    }
  }

  const out: PositionedTimeBlock[] = [];
  for (const cluster of clusters) {
    const laneEnds: number[] = [];
    const placed: Array<{ item: (typeof clipped)[number]; lane: number }> = [];
    for (const item of cluster.items) {
      let lane = laneEnds.findIndex((end) => end <= item.startHour + 1e-6);
      if (lane === -1) {
        lane = laneEnds.length;
        laneEnds.push(item.endHour);
      } else {
        laneEnds[lane] = item.endHour;
      }
      placed.push({ item, lane });
    }
    const laneCount = Math.max(1, laneEnds.length);
    for (const entry of placed) {
      out.push({
        block: entry.item.block,
        startHour: entry.item.startHour,
        endHour: entry.item.endHour,
        lane: entry.lane,
        laneCount,
      });
    }
  }
  return out;
}

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

export interface LocalClockTime {
  /** Local HH:MM clock string (00:00..23:59) */
  clock: string;
  /** Seconds component (0..59) */
  seconds: number;
  /** Total minutes since local midnight (0..1439) */
  minutes: number;
}

export function currentLocalClock(now: Date = new Date()): LocalClockTime {
  const h = now.getHours();
  const m = now.getMinutes();
  const s = now.getSeconds();
  return {
    clock: `${pad2(h)}:${pad2(m)}`,
    seconds: s,
    minutes: h * 60 + m,
  };
}

export function minutesToClock(mins: number): string {
  const clamped = Math.max(0, Math.min(24 * 60, Math.round(mins)));
  return `${pad2(Math.floor(clamped / 60))}:${pad2(clamped % 60)}`;
}

export function clockToMinutes(hhmm: string): number | null {
  const match = /^(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(hhmm.trim());
  if (!match) return null;
  const h = Number(match[1]);
  const m = Number(match[2]);
  if (h === 24 && m === 0) return 1440;
  if (h < 0 || h > 23 || m < 0 || m > 59) return null;
  return h * 60 + m;
}

export function clockToSeconds(clock: string, fallbackSeconds = 0): number | null {
  const match = /^(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(clock.trim());
  if (!match) return null;
  const h = Number(match[1]);
  const m = Number(match[2]);
  const s = match[3] !== undefined ? Number(match[3]) : fallbackSeconds;
  if (h === 24 && m === 0 && s === 0) return 24 * 3600;
  if (h < 0 || h > 23 || m < 0 || m > 59 || s < 0 || s > 59) return null;
  return h * 3600 + m * 60 + s;
}

/**
 * Resolves a local civil day (`YYYY-MM-DD`) and local clock (`HH:MM` or `HH:MM:SS`)
 * into a UTC ISO timestamp. The date is strictly anchored to `day`, never to today's date.
 */
export function dayClockToUtcIso(day: string, clock: string, fallbackSeconds = 0): string | null {
  const totalSec = clockToSeconds(clock, fallbackSeconds);
  if (totalSec === null) return null;
  const base = parseLocalDate(day);
  const h = Math.floor(totalSec / 3600);
  const m = Math.floor((totalSec % 3600) / 60);
  const s = totalSec % 60;
  base.setHours(h, m, s, 0);
  return base.toISOString();
}

export function utcIsoToDayClock(iso: string, day: string, isEnd = false): string {
  const { start: dayStart, end: dayEnd } = bounds(day);
  const ts = Date.parse(iso);
  if (Number.isNaN(ts)) return isEnd ? '10:00' : '09:00';
  if (isEnd && ts >= dayEnd) return '24:00';
  if (!isEnd && ts <= dayStart) return '00:00';
  const dt = new Date(ts);
  return `${pad2(dt.getHours())}:${pad2(dt.getMinutes())}`;
}

export function utcIsoToDaySeconds(iso: string, day: string, isEnd = false): number {
  const { start: dayStart, end: dayEnd } = bounds(day);
  const ts = Date.parse(iso);
  if (Number.isNaN(ts)) return 0;
  if (isEnd && ts >= dayEnd) return 0;
  if (!isEnd && ts <= dayStart) return 0;
  return new Date(ts).getSeconds();
}
