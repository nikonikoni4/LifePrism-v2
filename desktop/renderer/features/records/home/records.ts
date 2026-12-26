import type { RecordConfig } from '@bridge/home';
import type { RecordEntryDto, RecordTypeDto, MediaAttachmentDto } from '@bridge/types';
import { shiftDay as shiftDateKey } from '@renderer/shared/calendar';

export function recordDateRange(startKey: string, endKey: string) {
  const start = new Date(startKey + 'T12:00:00');
  start.setHours(0, 0, 0, 0);
  const next = new Date(endKey + 'T12:00:00');
  next.setDate(next.getDate() + 1);
  next.setHours(0, 0, 0, 0);
  return {
    startTime: start.toISOString(),
    endTime: new Date(next.getTime() - 1).toISOString().replace(/Z$/, '999Z'),
  };
}

export function recordWindowOptions(today: string, days: 7 | 30 | 90) {
  return recordDateRange(shiftDateKey(today, 1 - days), today);
}

export const modeNames = { recent: '最近记录', trend: '数值趋势', photos: '照片回顾' } as const;
export const ranges = [7, 30, 90] as const;

export function selectedFields(type: RecordTypeDto, keys: string[]) {
  return keys.flatMap((k) => type.fields.filter((f) => f.active && f.field_key === k));
}

export function recordsInRange(
  entries: RecordEntryDto[],
  type: RecordTypeDto,
  config: RecordConfig,
  today: string,
) {
  const from = new Date(shiftDateKey(today, 1 - config.days) + 'T00:00:00').getTime();
  const until = new Date(shiftDateKey(today, 1) + 'T00:00:00').getTime();
  return entries
    .filter((e) => {
      if (e.type_id !== type.id || e.source_kind !== type.source_kind) return false;
      const t = Date.parse(e.occurred_at);
      return (
        t >= from && t < until && (config.mode !== 'trend' || typeof e.fields[config.field] === 'number')
      );
    })
    .sort((a, b) => Date.parse(b.occurred_at) - Date.parse(a.occurred_at));
}

export function entryPhotos(entryId: string, media: readonly MediaAttachmentDto[]) {
  return media
    .filter(
      (m) =>
        m.owner_type === 'custom_record' &&
        m.owner_id === entryId &&
        m.media_kind === 'image' &&
        !m.deleted_at,
    )
    .sort((a, b) => a.sort_order - b.sort_order);
}

export function recentPhotos(items: RecordEntryDto[], media: readonly MediaAttachmentDto[]) {
  const order = new Map(items.map((e, i) => [e.id, i]));
  return media
    .filter(
      (m) =>
        m.owner_type === 'custom_record' &&
        m.media_kind === 'image' &&
        !m.deleted_at &&
        order.has(m.owner_id),
    )
    .sort((a, b) => order.get(a.owner_id)! - order.get(b.owner_id)! || a.sort_order - b.sort_order)
    .slice(0, 3);
}

export function isPurePhotoRecord(
  entry: RecordEntryDto | undefined,
  photos: readonly MediaAttachmentDto[],
  mode: RecordConfig['mode'],
) {
  if (!entry || mode === 'trend' || photos.length === 0) return false;
  return entry.content_md.trim().length === 0;
}
