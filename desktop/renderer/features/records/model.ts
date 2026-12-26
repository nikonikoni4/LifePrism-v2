import type {
  MediaAttachmentDto,
  RecordEntryDto,
  RecordTypeDto,
  RecordCommand,
  RecordsData,
} from '@bridge/types';
import { toDateTimeLocalInputValue } from '@renderer/shared/time';

export type Change = (id: string, seq: number, command: RecordCommand) => Promise<void>;
export type Item = {
  entry: RecordEntryDto;
  type: RecordTypeDto;
  typeState?: 'deleted' | 'missing';
  media: MediaAttachmentDto[];
};

// Out-of-order sync pages can temporarily leave a record without any type row.
// Keep those values readable without exposing a synthetic type to the type manager.
function unavailableType(entry: RecordEntryDto): RecordTypeDto {
  return {
    id: entry.type_id,
    name: '类型暂不可用',
    source_kind: entry.source_kind,
    description: '',
    archived: true,
    icon: 'NotebookPen',
    color: '#68716b',
    sort_order: 0,
    sync_seq: 0,
    fields: Object.keys(entry.fields).map((key) => ({
      field_key: key, display_name: key, kind: 'text', active: true, highlight: false, unit: '',
    })),
  };
}

export function displayItems(data?: RecordsData, attachments: MediaAttachmentDto[] = []): Item[] {
  if (!data) return [];
  const active = new Map(data.types.map((t) => [t.id, t]));
  const deleted = new Map(data.deletedTypes?.map((t) => [t.id, t]));
  const grouped = new Map<string, MediaAttachmentDto[]>();
  for (const attachment of attachments) {
    const group = grouped.get(attachment.owner_id) ?? [];
    group.push(attachment);
    grouped.set(attachment.owner_id, group);
  }
  return data.entries.map((entry) => {
    const media = grouped.get(entry.id) ?? [];
    const type = active.get(entry.type_id);
    if (type?.source_kind === entry.source_kind) return { entry, type, media };
    const retired = deleted.get(entry.type_id);
    if (retired?.source_kind === entry.source_kind) {
      return {
        entry, media, typeState: 'deleted',
        type: { ...retired, name: retired.name + '（已删除）' },
      };
    }
    return { entry, media, typeState: 'missing', type: unavailableType(entry) };
  });
}

export function localTime(date: Date) {
  return toDateTimeLocalInputValue(date);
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
