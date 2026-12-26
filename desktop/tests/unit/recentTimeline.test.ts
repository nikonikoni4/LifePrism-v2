import { describe, expect, it } from 'vitest';
import type { ActivityEntry, Category } from '@bridge/activity';
import type { TimeBlockDto } from '@bridge/timeBlocks';
import { categoryTree } from '@renderer/features/activity/data';
import {
  buildHomeTimelineSnapshot,
  resolveHomeTimelineWindow,
  shouldShowHourTick,
} from '@renderer/features/activity/recentTimelineModel';
import { asLog } from '@renderer/features/activity/timelineModel';

const DAY = '2026-12-25';

function localIso(hour: number, minute: number): string {
  return new Date(2026, 11, 25, hour, minute, 0, 0).toISOString();
}

function makeBlock(
  id: string,
  content: string,
  sh: number,
  sm: number,
  eh: number,
  em: number,
  color = '#bfdbfe',
): TimeBlockDto {
  return {
    id,
    content,
    started_at: localIso(sh, sm),
    ended_at: localIso(eh, em),
    color,
    created_at: localIso(0, 0),
    updated_at: localIso(0, 0),
    instance_id: 'win-test',
    sync_seq: 1,
  };
}

function makeActivity(
  id: string,
  sh: number,
  sm: number,
  eh: number,
  em: number,
  category_id: string | null,
): ActivityEntry {
  return {
    id,
    app: 'Code.exe',
    app_description: null,
    title: 'LifePrism',
    started_at: localIso(sh, sm),
    ended_at: localIso(eh, em),
    category_id,
    subcategory_id: null,
  };
}

const rawCategories: Category[] = [
  { id: 'cat-work', name: '开发', color: '#5B8FF9', enabled: true, parent_id: null },
  { id: 'cat-study', name: '阅读', color: '#5AD8A6', enabled: true, parent_id: null },
  { id: 'cat-comm', name: '沟通', color: '#E8684A', enabled: true, parent_id: null },
  { id: 'cat-life', name: '娱乐', color: '#F6BD16', enabled: true, parent_id: null },
];

describe('recentTimelineModel', () => {
  it('resolves 4-hour window aligned to current ongoing hour and clamps cleanly at midnight', () => {
    const evening = resolveHomeTimelineWindow(new Date(2026, 11, 25, 21, 35));
    expect(evening.startHour).toBe(18);
    expect(evening.endHour).toBe(22);
    expect(evening.hourCount).toBe(4);
    expect(evening.subtitle).toBe('18:00 – 21:35');
    expect(evening.nowLabel).toBe('21:35');

    const early = resolveHomeTimelineWindow(new Date(2026, 11, 25, 1, 20));
    expect(early.startHour).toBe(0);
    expect(early.endHour).toBe(2);
    expect(early.hourCount).toBe(2);
    expect(early.subtitle).toBe('00:00 – 01:20');

    const late = resolveHomeTimelineWindow(new Date(2026, 11, 25, 23, 59));
    expect(late.startHour).toBe(20);
    expect(late.endHour).toBe(24);
    expect(late.subtitle).toBe('20:00 – 23:59');
  });

  it('clips top/bottom boundaries to now, computes local lanes inside window, and folds top-3 PC categories', () => {
    const now = new Date(2026, 11, 25, 21, 35);
    const blocks: TimeBlockDto[] = [
      makeBlock('tb-early', '早会', 15, 0, 17, 30),
      makeBlock('tb-cross', '跨边界', 17, 10, 18, 45),
      makeBlock('tb-now', '专注编码', 20, 0, 22, 0),
      makeBlock('tb-overlap', '轻音乐', 20, 30, 21, 15),
    ];
    const logs = [
      makeActivity('a-old', 10, 0, 11, 0, 'cat-work'),
      makeActivity('a1', 20, 0, 20, 25, 'cat-work'),
      makeActivity('a2', 20, 25, 20, 40, 'cat-study'),
      makeActivity('a3', 20, 40, 20, 50, 'cat-comm'),
      makeActivity('a4', 20, 50, 20, 55, 'cat-life'),
      makeActivity('a5', 21, 5, 21, 50, 'cat-work'),
    ].map(asLog);

    const snap = buildHomeTimelineSnapshot({
      timeBlocks: blocks,
      logs,
      categories: categoryTree(rawCategories),
      day: DAY,
      now,
    });

    expect(snap.isEmpty).toBe(false);
    expect(snap.hasVisibleTimeBlocks).toBe(true);
    expect(snap.hasVisiblePcActivity).toBe(true);
    expect(snap.timeBlocks.map((b) => b.id)).toEqual(['tb-cross', 'tb-now', 'tb-overlap']);

    const cross = snap.timeBlocks.find((b) => b.id === 'tb-cross')!;
    expect(cross.clippedTop).toBe(true);
    expect(cross.clippedBottom).toBe(false);
    expect(cross.visibleStartHour).toBeCloseTo(18, 3);
    expect(cross.visibleEndHour).toBeCloseTo(18.75, 3);
    expect(cross.laneCount).toBe(1);

    const active = snap.timeBlocks.find((b) => b.id === 'tb-now')!;
    expect(active.clippedTop).toBe(false);
    expect(active.clippedBottom).toBe(true);
    expect(active.visibleEndHour).toBeCloseTo(21 + 35 / 60, 3);
    expect(active.laneCount).toBe(2);

    expect(snap.pcHours.map((r) => r.hour)).toEqual([18, 19, 20, 21]);
    const hr20 = snap.pcHours.find((r) => r.hour === 20)!;
    expect(hr20.categories).toHaveLength(4);
    expect(hr20.categories.at(-1)?.name).toBe('其他');
    expect(hr20.usedSec).toBeCloseTo(55 * 60, 0);

    const hr21 = snap.pcHours.find((r) => r.hour === 21)!;
    expect(hr21.usedSec).toBeCloseTo(30 * 60, 0);
  });

  it('reports empty slice when all records are outside the recent window and suppresses colliding ticks', () => {
    const now = new Date(2026, 11, 25, 21, 35);
    const snap = buildHomeTimelineSnapshot({
      timeBlocks: [makeBlock('tb-am', '晨读', 8, 0, 9, 0)],
      logs: [],
      categories: [],
      day: DAY,
      now,
    });
    expect(snap.isEmpty).toBe(true);

    const nearBottom = resolveHomeTimelineWindow(new Date(2026, 11, 25, 21, 55));
    expect(shouldShowHourTick(22, nearBottom, 44)).toBe(false);
    expect(shouldShowHourTick(20, nearBottom, 44)).toBe(true);
  });

  it('splits repeated clock times and never includes the second occurrence before it happens', () => {
    if (Intl.DateTimeFormat().resolvedOptions().timeZone !== 'America/New_York') return;
    const day = '2026-11-01';
    const times = { started_at: day + 'T05:50:00Z', ended_at: day + 'T06:10:00Z' };
    const block = { ...makeBlock('cross', '跨回拨', 1, 50, 2, 10), ...times };
    const later = { ...block, id: 'later', started_at: day + 'T06:05:00Z' };
    const view = (utc: string) => buildHomeTimelineSnapshot({
      day, timeBlocks: [block, later], logs: [asLog({ ...makeActivity('log', 1, 50, 2, 10, null), ...times })],
      categories: [], now: new Date(day + 'T' + utc + 'Z'),
    });
    expect(view('05:30:00').timeBlocks).toHaveLength(0);
    const during = view('06:05:00');
    expect(during.pcHours.find((h) => h.hour === 1)?.usedSec).toBe(900);
    const after = view('07:05:00');
    expect(after.pcHours.find((h) => h.hour === 1)?.usedSec).toBe(1200);
    const pieces = after.timeBlocks.filter((item) => item.content === '跨回拨' && item.id !== 'later');
    expect(pieces).toHaveLength(2);
    expect(new Set(pieces.map((item) => item.id)).size).toBe(2);
    expect(pieces.reduce((n, item) => n + item.visibleEndHour - item.visibleStartHour, 0)).toBeCloseTo(1 / 3);
  });

  it('keeps noon on the noon tick across New York DST transition days', () => {
    if (Intl.DateTimeFormat().resolvedOptions().timeZone !== 'America/New_York') return;
    for (const [day, startUtc, endUtc] of [
      ['2026-03-08', '2026-03-08T16:00:00.000Z', '2026-03-08T16:30:00.000Z'],
      ['2026-11-01', '2026-11-01T17:00:00.000Z', '2026-11-01T17:30:00.000Z'],
    ] as const) {
      const now = new Date(Date.parse(endUtc) + 15 * 60 * 1000);
      const block = {
        ...makeBlock('dst-noon', '午休', 12, 0, 12, 30),
        started_at: startUtc,
        ended_at: endUtc,
      };
      const result = buildHomeTimelineSnapshot({
        timeBlocks: [block],
        logs: [asLog({
          ...makeActivity('noon', 12, 0, 13, 0, null),
          started_at: startUtc, ended_at: new Date(Date.parse(startUtc) + 3_600_000).toISOString(),
        })],
        categories: [],
        day,
        now,
      });
      expect(result.pcHours.find((row) => row.hour === 12)?.usedSec).toBe(45 * 60);
      expect(result.timeBlocks[0]?.visibleStartHour).toBeCloseTo(12, 6);
      expect(result.timeBlocks[0]?.visibleEndHour).toBeCloseTo(12.5, 6);
    }
  });
});
