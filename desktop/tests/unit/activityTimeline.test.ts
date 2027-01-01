import { dayStats, historyDays } from '@renderer/features/activity/dashboardData';
import { categoryTree } from '@renderer/features/activity/data';
import { softenColor } from '@renderer/features/activity/colors';
import { overviewData, timeBars } from '@renderer/features/activity/overviewData';
import { expect, it } from 'vitest';
import { asLog, blocks, groupLogsByHour, hourAt } from '@renderer/features/activity/timelineModel';
import { activityCommand } from '@bridge/activity';
import { timeBlocksCommand } from '@bridge/timeBlocks';
import {
  TIME_BLOCK_PALETTE,
  clockToSeconds,
  currentLocalClock,
  dayClockToUtcIso,
  hexToRgba,
  layoutTimeBlocksForDay,
  snapYToMinutes,
  utcIsoToDaySeconds,
} from '@renderer/features/activity/timeBlockModel';
import { requestTimeBlocks } from '@renderer/platform/timeBlocksAdapter';

it('counts only the visible part of a cross-midnight record, once per hour', () => {
  const day = '2026-12-16';
  const iso = (hour: number) => new Date(hourAt(day, hour)).toISOString();
  const row = asLog({
    id: 'a',
    app: 'Code',
    title: '',
    started_at: iso(-1),
    ended_at: iso(2),
    category_id: null,
    subcategory_id: null,
    app_description: null,
  });
  const groups = groupLogsByHour([row], day);
  expect(groups.get(0)).toEqual([row]);
  expect(groups.get(1)).toEqual([row]);
  expect(groups.get(2)).toEqual([]);
  const [first, second] = blocks(
    [row],
    [],
    day,
    { enabled: true, categoryLevel: 'main', maxCategories: 3, hourGranularity: 3 },
    (color) => color,
  );
  expect(first?.categories[0]?.duration).toBe(7200);
  expect(first?.empty_percentage).toBeCloseTo(100 / 3);
  expect(second?.empty_percentage).toBe(100);
});
it('rejects empty, oversized and range-based deletion at the IPC boundary', () => {
  for (const data of [{ ids: [] }, { ids: Array(201).fill('a') }, { ids: ['a'], start: 0, end: 42 }]) {
    expect(activityCommand.safeParse({ kind: 'remove', data }).success).toBe(false);
  }
});

it('accepts optional sync ranges on classification edits and rejects invalid bounds', () => {
  const target = { category_id: 'cat-work', subcategory_id: null };
  expect(
    activityCommand.safeParse({
      kind: 'labels',
      data: { ids: ['a'], target, remember: true, sync: { start: null, end: 1000 } },
    }).success,
  ).toBe(true);
  expect(
    activityCommand.safeParse({
      kind: 'editMappings',
      data: { keys: [{ app: 'code', title: '' }], target, sync: { start: 1, end: null } },
    }).success,
  ).toBe(true);
  expect(
    activityCommand.safeParse({
      kind: 'labels',
      data: { ids: ['a'], target, remember: false, sync: { start: -1, end: null } },
    }).success,
  ).toBe(false);
});

it('uses the LifeWatch palette only for seed colors and keeps settings editable', () => {
  const category = { id: 'cat-work', name: '工作', parent_id: null, color: '#5B8FF9', enabled: true };
  const [work] = categoryTree([category]);
  expect(work?.storedColor).toBe(category.color);
  expect(work?.color).toBe('#3B82F6');
  expect(softenColor(work!.color)).toBe('#93C5FD');
  expect(categoryTree([{ ...category, color: '#123456' }])[0]?.color).toBe('#123456');
  expect(categoryTree([{ ...category, id: 'custom' }])[0]?.color).toBe(category.color);
});

it('matches LifeWatch thumbnail truncation and detail rounding for custom colors', () => {
  expect(softenColor('#123456', 'thumbnail')).toBe('#9bb7d3');
  expect(softenColor('#5c5fee', 'thumbnail')).toBe('#a5a7e0');
  expect(softenColor('#123456')).toBe('#9cb8d4');
  expect(softenColor('#3b82f6', 'thumbnail')).toBe('#93C5FD');
});

it('keeps active and idle time consistent across the chart and the six stacked bars', () => {
  const day = '2026-12-16';
  const start = hourAt(day, 9);
  const row = asLog({
    id: 'a',
    app: 'Editor',
    title: '',
    started_at: new Date(start - 60000).toISOString(),
    ended_at: new Date(start + 48 * 60000).toISOString(),
    category_id: 'cat-work',
    subcategory_id: null,
    app_description: null,
  });
  const data = overviewData(day, 9, 10, [row], []);
  expect(data.active).toBe(48 * 60);
  expect(data.groups.map((group) => group.seconds)).toEqual([48 * 60, 12 * 60]);
  expect(data.groups[0]?.children?.[0]?.name).toBe('Editor');
  const bars = timeBars(data.groups, start, data.end);
  expect(bars.map((slot) => slot.g0)).toEqual([10, 10, 10, 10, 8, 0]);
  expect(bars.map((slot) => slot.g1)).toEqual([0, 0, 0, 0, 2, 10]);
});

it('uses the original 30-day window, daily ranking denominator and two-hour chart intervals', () => {
  const day = '2026-12-16';
  const days = historyDays(day);
  const recent = historyDays(day, '2026-12-18');
  expect(recent).toHaveLength(30);
  expect([recent[0], recent[27], recent.at(-1)]).toEqual(['2026-11-19', day, '2026-12-18']);
  expect(historyDays(day, '2027-01-01')).toEqual(days);
  expect(days).toHaveLength(30);
  expect([days[0], days[15], days.at(-1)]).toEqual(['2026-12-01', day, '2026-12-30']);
  const row = {
    id: 'a',
    app: 'Editor',
    title: '标题',
    category_id: 'cat-work',
    subcategory_id: 'sub-work',
    app_description: null,
    started_at: new Date(hourAt(day, -1)).toISOString(),
    ended_at: new Date(hourAt(day, 3)).toISOString(),
  };
  const logs = [
    asLog(row),
    asLog({
      ...row,
      id: 'b',
      category_id: null,
      subcategory_id: null,
      title: '',
      started_at: row.ended_at,
      ended_at: new Date(hourAt(day, 4)).toISOString(),
    }),
  ];
  expect(dayStats(day, logs, 'sub-work')).toEqual({
    filtered: 10800,
    apps: [{ name: 'Editor', seconds: 14400, percent: 100 }],
    titles: [{ name: '标题', seconds: 10800, percent: 75 }],
  });
  const data = overviewData(day, 0, 24, logs, [], false);
  expect(data.groups.some((g) => g.id === 'idle')).toBe(false);
  const bars = timeBars(data.groups, data.start, data.end, day);
  expect(bars).toHaveLength(12);
  expect(bars[0]?.g0).toBe(120);
  expect(bars[1]?.g0).toBe(60);
  expect(bars[1]?.g1).toBe(60);
});

it('validates timeBlocks IPC commands and packs overlapping blocks into non-colliding lanes', () => {
  expect(
    timeBlocksCommand.safeParse({
      kind: 'create',
      data: {
        content: '午饭与散步',
        started_at: '2026-12-21T04:00:00.000Z',
        ended_at: '2026-12-21T05:00:00.000Z',
        color: '#93c5fd',
      },
    }).success,
  ).toBe(true);
  expect(
    timeBlocksCommand.safeParse({
      kind: 'create',
      data: {
        content: '   ',
        started_at: '2026-12-21T04:00:00.000Z',
        ended_at: '2026-12-21T05:00:00.000Z',
        color: '#93c5fd',
      },
    }).success,
  ).toBe(false);
  expect(
    timeBlocksCommand.safeParse({
      kind: 'create',
      data: {
        content: '坏颜色',
        started_at: '2026-12-21T04:00:00.000Z',
        ended_at: '2026-12-21T05:00:00.000Z',
        color: 'blue',
      },
    }).success,
  ).toBe(false);
  expect(
    timeBlocksCommand.safeParse({
      kind: 'update',
      data: { id: 'tb-1', color: '#86efac' },
    }).success,
  ).toBe(true);

  const day = '2026-12-16';
  const iso = (hour: number) => new Date(hourAt(day, hour)).toISOString();
  const layouts = layoutTimeBlocksForDay(
    [
      {
        id: 'tb-a',
        content: '跨午夜块',
        started_at: iso(-1),
        ended_at: iso(3),
        color: '#93c5fd',
        created_at: iso(-1),
        updated_at: iso(-1),
        instance_id: 'win',
        sync_seq: 1,
      },
      {
        id: 'tb-b',
        content: '重叠块',
        started_at: iso(1),
        ended_at: iso(4),
        color: '#fdba74',
        created_at: iso(1),
        updated_at: iso(1),
        instance_id: 'win',
        sync_seq: 2,
      },
      {
        id: 'tb-c',
        content: '独立块',
        started_at: iso(6),
        ended_at: iso(7),
        color: '#86efac',
        created_at: iso(6),
        updated_at: iso(6),
        instance_id: 'win',
        sync_seq: 3,
      },
    ],
    day,
  );
  expect(layouts).toHaveLength(3);
  expect(layouts[0]).toMatchObject({
    startHour: 0,
    endHour: 3,
    lane: 0,
    laneCount: 2,
  });
  expect(layouts[1]).toMatchObject({
    startHour: 1,
    endHour: 4,
    lane: 1,
    laneCount: 2,
  });
  expect(layouts[2]).toMatchObject({
    startHour: 6,
    endHour: 7,
    lane: 0,
    laneCount: 1,
  });
});

it('provides a 10-color pastel palette, 50% wash rgba conversion, 5-minute snapping, and stale-preload error guard', async () => {
  expect(TIME_BLOCK_PALETTE).toHaveLength(10);
  for (const swatch of TIME_BLOCK_PALETTE) {
    expect(swatch.fill).toMatch(/^#[0-9a-f]{6}$/);
  }
  expect(hexToRgba('#a5f3fc', 0.5)).toBe('rgba(165, 243, 252, 0.5)');
  expect(hexToRgba('not-hex', 0.5)).toBe('not-hex');

  expect(snapYToMinutes(0, 100, 5)).toBe(0);
  expect(snapYToMinutes(908, 100, 5)).toBe(545); // 09:05
  expect(snapYToMinutes(950, 100, 5)).toBe(570); // 09:30
  expect(snapYToMinutes(2400, 100, 5)).toBe(23 * 60 + 55);
  expect(snapYToMinutes(2400, 100, 5, 24 * 60)).toBe(24 * 60);

  const prevBridge = window.lifeprism;
  try {
    // Simulate stale Electron preload where timeBlocks is not exposed yet
    window.lifeprism = {} as typeof window.lifeprism;
    await expect(
      requestTimeBlocks({ kind: 'list', data: { start: 0, end: 86_400_000 } }),
    ).rejects.toThrow('请重启 LifePrism 桌面应用后再试');
  } finally {
    window.lifeprism = prevBridge;
  }
});

it('anchors default current HH:MM:SS end time strictly to the viewed day rather than today', () => {
  // Wall clock is 2026-12-21 14:23:47 local time, while user is viewing yesterday 2026-12-20.
  const now = new Date(2026, 11, 21, 14, 23, 47, 0);
  const clock = currentLocalClock(now);
  expect(clock).toEqual({ clock: '14:23', seconds: 47, minutes: 14 * 60 + 23 });

  const startIso = dayClockToUtcIso('2026-12-20', '09:30', 0);
  const endIso = dayClockToUtcIso('2026-12-20', clock.clock, clock.seconds);
  expect(startIso).toBe(new Date(2026, 11, 20, 9, 30, 0, 0).toISOString());
  expect(endIso).toBe(new Date(2026, 11, 20, 14, 23, 47, 0).toISOString());
  expect(endIso).not.toBe(now.toISOString());

  // Same-minute creation (14:23:00 -> 14:23:47) stays valid and preserves seconds on edit.
  expect(clockToSeconds('14:23', 47)!).toBeGreaterThan(clockToSeconds('14:23', 0)!);
  expect(utcIsoToDaySeconds(endIso!, '2026-12-20', true)).toBe(47);
});
