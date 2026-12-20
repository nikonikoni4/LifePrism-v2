import { describe, expect, it } from 'vitest';
import { periodDays, rangeLabel, shiftPeriod } from '@renderer/shared/calendar';
import { accumulator, seriesFor } from '@renderer/features/activity/report/data';
import { monotonePath } from '@renderer/features/activity/report/TrendCard';
import { categoryTree } from '@renderer/features/activity/data';
import { arrange } from '@renderer/features/canvas/layout';
import { variant } from '@renderer/features/activity/colors';

describe('report calendar and aggregation', () => {
  it('uses local Monday, clamps shorter months and spans years', () => {
    expect(periodDays('weekly', '2026-01-02')[0]).toBe('2025-12-29');
    expect(rangeLabel('weekly', '2026-01-02')).toBe('2025年12月29日 – 2026年1月4日');
    expect(periodDays('monthly', '2024-02-01')).toHaveLength(29);
    expect(shiftPeriod('monthly', '2024-03-31', -1)).toBe('2024-02-29');
  });
  it('clips both ends, splits midnight and hour boundaries and keeps user-chosen category colors', () => {
    const days = ['2024-02-28', '2024-02-29'];
    const range = accumulator(days, false);
    const hour = accumulator(days.slice(0, 1), true);
    const input = { app: 'Editor', category_id: 'cat-work', subcategory_id: 'write' };
    for (const [start, end] of [
      ['2024-02-27T23:59', '2024-02-28T00:10'],
      ['2024-02-28T22:45', '2024-02-29T00:30'],
      ['2024-02-29T23:50', '2024-03-01T00:30'],
    ] as const) {
      const row = {
        ...input,
        started_at: new Date(start).toISOString(),
        ended_at: new Date(end).toISOString(),
      };
      range.add(row);
      hour.add(row);
    }
    const categories = categoryTree([
      { id: 'cat-work', parent_id: null, enabled: true, name: '工作', color: '#123456' },
      { id: 'write', parent_id: 'cat-work', enabled: true, name: '写作', color: '#FF9988' },
    ]);
    const [work] = seriesFor(range.groups, categories);
    expect(work?.points).toEqual([85 * 60, 40 * 60]);
    expect(work?.seconds).toBe(125 * 60);
    expect(work?.color).toBe('#123456');
    expect(work?.children[0]?.color).toBe('#FF9988');
    expect(work?.children[0]?.children[0]?.color).toBe(variant('#FF9988', 0, 1, true));
    expect(hour.groups.get('cat-work')?.points.slice(22)).toEqual([900, 3600]);
    const missing = seriesFor(range.groups, []);
    expect(missing[0]?.name).toBe('未分类');
    expect(missing[0]?.seconds).toBe(work?.seconds);
  });
  it('places more than one large home extension', () => {
    const items = Array.from({ length: 3 }, (_, i) => ({
      id: 'test' + i,
      kind: 'test.widget' as const,
      size: 'l' as const,
    }));
    const { cells } = arrange(items, 1080);
    expect(new Set([...cells.values()].map((v) => v.area)).size).toBe(3);
  });
  it('draws a single continuous monotone spline without overshooting zero or flattening slopes', () => {
    const points = [
      { x: 0, y: 200 },
      { x: 30, y: 200 },
      { x: 60, y: 20 },
      { x: 90, y: 110 },
      { x: 120, y: 200 },
      { x: 150, y: 140 },
      { x: 180, y: 100 },
    ];
    const d = monotonePath(points);
    expect(d.match(/M/g)).toHaveLength(1);
    const segments = [...d.matchAll(/C([-\d.]+) ([-\d.]+) ([-\d.]+) ([-\d.]+) ([-\d.]+) ([-\d.]+)/g)];
    expect(segments).toHaveLength(points.length - 1);
    segments.forEach((seg, i) => {
      const y1 = Number(seg[2]);
      const y2 = Number(seg[4]);
      const lo = Math.min(points[i]!.y, points[i + 1]!.y);
      const hi = Math.max(points[i]!.y, points[i + 1]!.y);
      expect(y1).toBeGreaterThanOrEqual(lo - 1e-6);
      expect(y1).toBeLessThanOrEqual(hi + 1e-6);
      expect(y2).toBeGreaterThanOrEqual(lo - 1e-6);
      expect(y2).toBeLessThanOrEqual(hi + 1e-6);
    });
    // Interior monotonic slope at index 3 (20 -> 110 -> 200) must not flatten into a horizontal shelf.
    const segInto3 = segments[2]!;
    const segOutOf3 = segments[3]!;
    expect(Number(segInto3[4])).toBeLessThan(110);
    expect(Number(segOutOf3[2])).toBeGreaterThan(110);
  });
});
