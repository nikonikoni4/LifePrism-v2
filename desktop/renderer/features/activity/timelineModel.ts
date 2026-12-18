import { disabledColor } from './colors';
import type { ActivityEntry } from '@bridge/activity';
import { duration, parseLocalDate, type TreeItem } from './data';

export type ActivityLogItem = ActivityEntry & { duration: number; start: number; end: number };
export type TimelineBlockStats = {
  start_hour: number;
  end_hour: number;
  empty_percentage: number;
  categories: { id: string; name: string; color: string; percentage: number; duration: number }[];
};
export type ThumbnailConfig = {
  enabled: boolean;
  hourGranularity: number;
  categoryLevel: 'main' | 'sub';
  maxCategories: number;
};

// Local midnight boundaries also handle records that overlap two different dates.
export function hourAt(day: string, hour: number) {
  const date = parseLocalDate(day);
  date.setHours(hour);
  return date.getTime();
}
export function asLog(row: ActivityEntry): ActivityLogItem {
  return {
    ...row,
    start: Date.parse(row.started_at),
    end: Date.parse(row.ended_at),
    duration: duration(row),
  };
}
export function overlap(log: ActivityLogItem, start: number, end: number) {
  return Math.max(0, Math.min(log.end, end) - Math.max(log.start, start)) / 1000;
}
export function groupLogsByHour(logs: ActivityLogItem[], day: string) {
  const groups = new Map<number, ActivityLogItem[]>();
  for (let hour = 0; hour < 24; hour++) {
    const start = hourAt(day, hour),
      end = hourAt(day, hour + 1);
    groups.set(
      hour,
      logs.filter((log) => overlap(log, start, end) > 0),
    );
  }
  return groups;
}
export function getHourEventStyle(log: ActivityLogItem, hour: number, day: string) {
  const start = hourAt(day, hour),
    end = hourAt(day, hour + 1);
  const span = end - start;
  if (span <= 0) return { left: '0%', width: '0%' };
  const left = (Math.max(0, log.start - start) * 100) / span;
  const width = (overlap(log, start, end) * 100000) / span;
  return { left: left + '%', width: Math.min(100 - left, Math.max(width, 0.5)) + '%' };
}
export function blocks(
  logs: ActivityLogItem[],
  cats: TreeItem[],
  day: string,
  config: ThumbnailConfig,
  soften: (color: string) => string,
): TimelineBlockStats[] {
  const lookup = new Map(cats.flatMap((c) => [c, ...c.subcategories]).map((c) => [c.id, c]));
  const step = config.hourGranularity;
  return Array.from({ length: 24 / step }, (_, i) => {
    const start_hour = i * step,
      end_hour = start_hour + step;
    const start = hourAt(day, start_hour),
      end = hourAt(day, end_hour);
    const totals = new Map<string, number>();
    for (const log of logs) {
      const seconds = overlap(log, start, end);
      if (!seconds) continue;
      const key = (config.categoryLevel === 'sub' ? log.subcategory_id : null) ?? log.category_id ?? '';
      totals.set(key, (totals.get(key) ?? 0) + seconds);
    }
    const used = Array.from(totals.values()).reduce((a, b) => a + b, 0);
    const capacity = Math.max(used, (end - start) / 1000, 1);
    const categories = Array.from(totals, ([id, duration]) => {
      const cat = lookup.get(id);
      return {
        id,
        name: cat?.name ?? '未分类',
        duration,
        color: cat
          ? !cat.enabled || cat.color === disabledColor
            ? disabledColor
            : soften(cat.color)
          : soften('#9CA3AF'),
        percentage: (100 * duration) / capacity,
      };
    }).sort((a, b) => b.duration - a.duration);
    return { start_hour, end_hour, categories, empty_percentage: Math.max(0, 100 * (1 - used / capacity)) };
  });
}
