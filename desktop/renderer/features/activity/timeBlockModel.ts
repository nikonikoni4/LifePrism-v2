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
  { id: 'rose', name: '樱花粉', fill: '#fecdd3', accent: '#e11d48', ink: '#881337' },
  { id: 'peach', name: '暖杏橙', fill: '#fed7aa', accent: '#ea580c', ink: '#7c2d12' },
  { id: 'amber', name: '浅鹅黄', fill: '#fef08a', accent: '#ca8a04', ink: '#713f12' },
  { id: 'lime', name: '嫩芽绿', fill: '#bbf7d0', accent: '#16a34a', ink: '#14532d' },
  { id: 'mint', name: '薄荷绿', fill: '#a7f3d0', accent: '#059669', ink: '#064e3b' },
  { id: 'cyan', name: '晴空青', fill: '#a5f3fc', accent: '#0891b2', ink: '#164e63' },
  { id: 'sky', name: '淡天蓝', fill: '#bfdbfe', accent: '#2563eb', ink: '#1e3a8a' },
  { id: 'indigo', name: '薰衣草', fill: '#c7d2fe', accent: '#4f46e5', ink: '#312e81' },
  { id: 'violet', name: '丁香紫', fill: '#e9d5ff', accent: '#9333ea', ink: '#581c87' },
  { id: 'pink', name: '蔷薇粉', fill: '#fbcfe8', accent: '#db2777', ink: '#831843' },
];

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

export function minutesToClock(mins: number): string {
  const clamped = Math.max(0, Math.min(24 * 60, Math.round(mins)));
  return `${pad2(Math.floor(clamped / 60))}:${pad2(clamped % 60)}`;
}

export function clockToMinutes(hhmm: string): number | null {
  const match = /^(\d{2}):(\d{2})$/.exec(hhmm.trim());
  if (!match) return null;
  const h = Number(match[1]);
  const m = Number(match[2]);
  if (h === 24 && m === 0) return 1440;
  if (h < 0 || h > 23 || m < 0 || m > 59) return null;
  return h * 60 + m;
}

export function dayClockToUtcIso(day: string, hhmm: string): string | null {
  const mins = clockToMinutes(hhmm);
  if (mins === null) return null;
  const base = parseLocalDate(day);
  base.setHours(Math.floor(mins / 60), mins % 60, 0, 0);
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
