import type {
  MediaAttachmentDto,
  RecordEntryDto,
  RecordTypeDto,
  RecordCommand,
} from '@bridge/types';

export type Change = (id: string, seq: number, command: RecordCommand) => Promise<void>;
export type Item = { entry: RecordEntryDto; type: RecordTypeDto; media: MediaAttachmentDto[] };

export function localTime(date: Date) {
  const local = new Date(date.getTime() - date.getTimezoneOffset() * 60000);
  return local.toISOString().slice(0, 16);
}

export function filterItems(items: Item[], query: string, from: string, to: string) {
  const needle = query.trim().toLowerCase();
  return items.filter(({ entry, media }) => {
    const day = localTime(new Date(entry.occurred_at)).slice(0, 10);
    if ((from && day < from) || (to && day > to)) return false;
    return (
      !needle ||
      [
        entry.content_md,
        ...Object.values(entry.fields),
        ...media.map((m) => m.transcript_text),
      ].some((value) => typeof value === 'string' && value.toLowerCase().includes(needle))
    );
  });
}

export type Aggregation = 'points' | 'mean' | 'sum';
export function series(items: Item[], field: string, mode: Aggregation) {
  const points = items
    .flatMap(({ entry }) => {
      const value = entry.fields[field];
      return typeof value === 'number' ? [{ time: entry.occurred_at, value }] : [];
    })
    .sort((a, b) => a.time.localeCompare(b.time));
  if (mode === 'points')
    return points.map((p) => ({ ...p, time: localTime(new Date(p.time)).replace('T', ' ') }));
  const days = new Map<string, { sum: number; count: number }>();
  for (const point of points) {
    const day = localTime(new Date(point.time)).slice(0, 10);
    const current = days.get(day) ?? { sum: 0, count: 0 };
    days.set(day, { sum: current.sum + point.value, count: current.count + 1 });
  }
  return [...days].map(([time, { sum, count }]) => ({
    time,
    value: mode === 'sum' ? sum : sum / count,
  }));
}

export function errorText(e: unknown) {
  return e instanceof Error
    ? e.message.replace(/^Error invoking remote method .*?Error: /, '')
    : '操作失败，请重试';
}
