import { useMemo } from 'react';
import { useQuery } from '@tanstack/react-query';
import type { ActivityEntry } from '@bridge/activity';
import type { CardProps } from '@renderer/shared/widgets';
import { activityPages, useCategories, type TreeItem } from '../data';
import { disabledColor, variant } from '../colors';
import { hourAt } from '../timelineModel';

export interface Slice {
  id: string;
  name: string;
  seconds: number;
  color: string;
  children: Slice[];
}
export interface Series extends Slice {
  points: number[];
}
type Totals = { points: number[]; branches: Map<string, Map<string, number>> };
type Entry = Pick<ActivityEntry, 'started_at' | 'ended_at' | 'category_id' | 'subcategory_id' | 'app'>;

// Fold each page into time buckets and category totals before asking for the
// next. Window titles and raw logs never enter the report query cache.
export function accumulator(days: readonly string[], hourly: boolean) {
  const edges = hourly
    ? Array.from({ length: 25 }, (_, h) => hourAt(days[0]!, h))
    : [...days.map((d) => hourAt(d, 0)), hourAt(days.at(-1)!, 24)];
  const groups = new Map<string, Totals>();
  function add(row: Entry) {
    const start = Math.max(edges[0]!, Date.parse(row.started_at));
    const end = Math.min(edges.at(-1)!, Date.parse(row.ended_at));
    if (!(end > start)) return;
    const id = row.category_id ?? '',
      sub = row.subcategory_id ?? '';
    let group = groups.get(id);
    if (!group) {
      group = { points: Array<number>(edges.length - 1).fill(0), branches: new Map() };
      groups.set(id, group);
    }
    for (let i = 0; i < edges.length - 1 && edges[i]! < end; i++) {
      if (edges[i + 1]! <= start) continue;
      group.points[i]! += (Math.min(end, edges[i + 1]!) - Math.max(start, edges[i]!)) / 1000;
    }
    let apps = group.branches.get(sub);
    if (!apps) {
      apps = new Map();
      group.branches.set(sub, apps);
    }
    apps.set(row.app, (apps.get(row.app) ?? 0) + (end - start) / 1000);
  }
  return { groups, add };
}

const unassigned = '#9CA3AF';
const sum = (items: number[]) => items.reduce((s, n) => s + n, 0);
function applications(apps: Map<string, number>, color: string): Slice[] {
  const sorted = [...apps].sort((a, b) => b[1] - a[1]);
  const top: Slice[] = sorted.slice(0, 5).map(([name, seconds], i, list) => ({
    id: 'app:' + name,
    name,
    seconds,
    color: variant(color, i, list.length, true),
    children: [],
  }));
  if (sorted.length > 5)
    top.push({
      id: 'rest',
      name: '其他应用',
      seconds: sum(sorted.slice(5).map(([, n]) => n)),
      color: unassigned,
      children: [],
    });
  return top;
}
export function seriesFor(groups: Map<string, Totals>, categories: TreeItem[]): Series[] {
  return [...groups]
    .map(([id, { points, branches }]) => {
      const parent = categories.find((c) => c.id === id);
      const color = parent ? (parent.enabled ? parent.color : disabledColor) : unassigned;
      const children: Slice[] =
        branches.size === 1 && branches.has('')
          ? applications(branches.get('')!, color)
          : [...branches]
              .map(([key, apps]) => {
                const sub = parent?.subcategories.find((c) => c.id === key);
                const tone = sub?.color ?? unassigned;
                return {
                  id: 'sub:' + key,
                  name: sub?.name ?? '未分类',
                  color: tone,
                  seconds: sum([...apps.values()]),
                  children: applications(apps, tone),
                };
              })
              .sort((a, b) => b.seconds - a.seconds);
      return {
        id: 'cat:' + id,
        name: parent?.name ?? '未分类',
        color,
        seconds: sum(points),
        points,
        children,
      };
    })
    .sort((a, b) => b.seconds - a.seconds);
}
export function useReportActivity({ instance, view, days, today }: CardProps) {
  const { categories, query } = useCategories();
  const first = days[0]!,
    last = days.at(-1)! > today ? today : days.at(-1)!;
  const hourly = view === 'daily';
  const enabled = new Date(first + 'T00:00:00').getTime() >= 0;
  const logs = useQuery({
    queryKey: ['activity', 'report', instance, view, first, last],
    enabled,
    staleTime: 30000,
    refetchInterval: last === today ? 30000 : false,
    queryFn: async ({ signal }) => {
      const { add, groups } = accumulator(days, hourly);
      for await (const rows of activityPages(first, last, signal)) for (const row of rows) add(row);
      return groups;
    },
  });
  const series = useMemo(() => (logs.data ? seriesFor(logs.data, categories) : []), [logs.data, categories]);
  return {
    series,
    total: sum(series.map((c) => c.seconds)),
    pending: enabled && (!query.data || !logs.data),
    error: query.isError || logs.isError,
    retry: () => {
      void query.refetch();
      void logs.refetch();
    },
  };
}
