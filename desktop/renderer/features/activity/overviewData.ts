import { formatLocalClock } from '@renderer/shared/time';
import { variant, disabledColor } from './colors';
import { hourAt, overlap, type ActivityLogItem } from './timelineModel';
import type { TreeItem } from './data';

export interface Segment {
  id: string;
  name: string;
  color: string;
  seconds: number;
  entries: ActivityLogItem[];
  children?: Segment[];
}
function split(entries: ActivityLogItem[], by: (row: ActivityLogItem) => string, start: number, end: number) {
  const groups = new Map<string, ActivityLogItem[]>();
  for (const row of entries) {
    const key = by(row);
    const group = groups.get(key);
    if (group) group.push(row);
    else groups.set(key, [row]);
  }
  return Array.from(groups, ([key, items]) => ({
    key,
    entries: items,
    seconds: items.reduce((sum, row) => sum + overlap(row, start, end), 0),
  })).sort((a, b) => b.seconds - a.seconds);
}
export function overviewData(
  day: string,
  startHour: number,
  endHour: number,
  logs: ActivityLogItem[],
  categories: TreeItem[],
  includeIdle = true,
) {
  const start = hourAt(day, startHour),
    end = hourAt(day, endHour);
  const items = logs.filter((row) => overlap(row, start, end) > 0);
  function apps(entries: ActivityLogItem[], color: string, parent: string): Segment[] {
    const parts = split(entries, (row) => row.app, start, end);
    const top = parts.slice(0, 5).map((part, i) => ({
      ...part,
      name: part.key,
      id: parent + '-app' + i,
      color: variant(color, i, Math.min(5, parts.length), true),
    }));
    const rest = parts.slice(5);
    if (rest.length)
      top.push({
        key: 'other',
        id: parent + '-other',
        name: '其他应用',
        color: '#9CA3AF',
        entries: rest.flatMap((g) => g.entries),
        seconds: rest.reduce((s, g) => s + g.seconds, 0),
      });
    return top;
  }
  const groups: Segment[] = split(items, (row) => row.category_id ?? '', start, end).map((part) => {
    const cat = categories.find((c) => c.id === part.key);
    const id = 'cat:' + part.key;
    const color = cat ? (cat.enabled ? cat.color : disabledColor) : '#9CA3AF';
    const children = part.entries.some((row) => row.subcategory_id)
      ? split(part.entries, (row) => row.subcategory_id ?? '', start, end).map((sub) => {
          const child = cat?.subcategories.find((s) => s.id === sub.key);
          const subId = id + '-sub:' + sub.key;
          const subColor = child?.color ?? '#9CA3AF';
          return {
            ...sub,
            id: subId,
            name: child?.name ?? '未分类',
            color: subColor,
            children: apps(sub.entries, subColor, subId),
          };
        })
      : apps(part.entries, color, id);
    return { ...part, id, name: cat?.name ?? '未分类', color, children };
  });
  const active = groups.reduce((sum, g) => sum + g.seconds, 0);
  const idle = (end - start) / 1000 - active;
  if (includeIdle && idle > 0)
    groups.push({ id: 'idle', name: '空闲', color: '#E5E7EB', entries: [], seconds: idle });
  return { groups, items, start, end, active };
}

export function timeBars(groups: Segment[], start: number, end: number, day?: string) {
  const hm = (ms: number) => formatLocalClock(ms);
  const boundary = (i: number) => (day ? hourAt(day, i * 2) : start + ((end - start) * i) / 6);
  return Array.from({ length: day ? 12 : 6 }, (_, i) => {
    const lo = boundary(i),
      hi = boundary(i + 1);
    const slot: Record<string, string | number> = {
      timeRange: day ? `${i * 2}-${i * 2 + 2}时` : hm(lo) + '-' + hm(hi),
    };
    let used = 0;
    groups.forEach((g, index) => {
      const seconds =
        g.id === 'idle'
          ? Math.max(0, (hi - lo) / 1000 - used)
          : g.entries.reduce((n, row) => n + overlap(row, lo, hi), 0);
      used += seconds;
      slot['g' + index] = Math.round(seconds / 6) / 10;
    });
    return slot;
  });
}
