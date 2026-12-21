import { useMemo } from 'react';
import { useQuery, useQueryClient, useMutation } from '@tanstack/react-query';
import type { ActivityCommand, Category, ActivityEntry } from '@bridge/activity';
import type { TimeBlockDto, TimeBlocksCommand } from '@bridge/timeBlocks';
import { requestActivity } from '@renderer/platform/activityAdapter';
import { requestTimeBlocks } from '@renderer/platform/timeBlocksAdapter';
import { formatLocalClock, formatLocalDateKey, useToday } from '@renderer/shared/time';

import { categoryColor, childColor } from './colors';
export type DisplayCategory = Category & { storedColor: string };
export type TreeItem = DisplayCategory & { subcategories: DisplayCategory[] };

export function categoryTree(rows: Category[]): TreeItem[] {
  return rows
    .filter((c) => !c.parent_id)
    .map((parent) => {
      const children = rows.filter((c) => c.parent_id === parent.id);
      const enabled = children.filter((c) => c.enabled);
      return {
        ...parent,
        storedColor: parent.color,
        color: categoryColor(parent),
        subcategories: children.map((child) => ({
          ...child,
          storedColor: child.color,
          color: childColor(parent, child, enabled.indexOf(child), enabled.length),
        })),
      };
    });
}
export function useCategories() {
  const query = useQuery({
    queryKey: ['activity', 'categories'],
    queryFn: () => requestActivity({ kind: 'categories' }),
  });
  const categories = useMemo(() => categoryTree(query.data ?? []), [query.data]);
  return { categories, query };
}

export function useEdit() {
  const client = useQueryClient();
  return useMutation({
    mutationFn: async (command: Exclude<ActivityCommand, { kind: 'logs' | 'mappings' | 'categories' }>) =>
      requestActivity(command),
    onSuccess: async (_, command) => {
      if (command.kind === 'remove') {
        const ids = new Set(command.data.ids);
        await client.cancelQueries({ queryKey: ['activity', 'day'] });
        client.setQueriesData<ActivityEntry[]>({ queryKey: ['activity', 'day'] }, (data) =>
          data?.filter((item) => !ids.has(item.id)),
        );
      }
      await client.invalidateQueries({ queryKey: ['activity'] });
    },
  });
}

export const dateKey = (d: Date): string => formatLocalDateKey(d);
export const parseLocalDate = (day: string) => new Date(day + 'T00:00:00');
export function bounds(first: string, last = first) {
  const end = parseLocalDate(last);
  end.setDate(end.getDate() + 1);
  return { start: parseLocalDate(first).getTime(), end: end.getTime() };
}
export async function* activityPages(first: string, last: string, signal: AbortSignal) {
  const range = bounds(first, last);
  let offset = 0;
  for (;;) {
    signal.throwIfAborted();
    const page = await requestActivity({
      kind: 'logs',
      data: {
        ...range,
        category: null,
        sub: null,
        search: '',
        order: 'oldest',
        limit: 1000,
        offset,
      },
    });
    signal.throwIfAborted();
    yield page.items;
    offset += page.items.length;
    if (!page.items.length || offset >= page.total) return;
  }
}
export function useDay(day: string) {
  const today = useToday();
  return useQuery({
    queryKey: ['activity', 'day', day],
    refetchInterval: day === today ? 30000 : false,
    queryFn: async ({ signal }) => {
      const rows: ActivityEntry[] = [];
      for await (const items of activityPages(day, day, signal)) rows.push(...items);
      return rows;
    },
  });
}
export function useDayTimeBlocks(day: string) {
  return useQuery({
    queryKey: ['timeBlocks', 'day', day],
    queryFn: async () => {
      const range = bounds(day);
      const res = await requestTimeBlocks({ kind: 'list', data: range });
      return res.items;
    },
  });
}

export function useTimeBlockMutation() {
  const client = useQueryClient();
  return useMutation({
    mutationFn: async (
      command: Exclude<TimeBlocksCommand, { kind: 'list' }>,
    ): Promise<TimeBlockDto | null> => requestTimeBlocks(command),
    onSuccess: async () => {
      await client.invalidateQueries({ queryKey: ['timeBlocks'] });
    },
  });
}

export const clock = (iso: string) => formatLocalClock(iso, { seconds: true });
export const duration = (log: ActivityEntry) =>
  (Date.parse(log.ended_at) - Date.parse(log.started_at)) / 1000;
export function formatDuration(sec: number) {
  const hours = Math.floor(sec / 3600),
    mins = Math.floor(sec / 60) % 60;
  if (hours) return mins ? `${hours}小时${mins}分` : `${hours}小时`;
  return mins ? `${mins}分钟` : `${Math.round(sec)}秒`;
}
export function message(error: Error) {
  return error.message.split('Error: ').at(-1);
}
