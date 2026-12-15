import { describe, it, expect } from 'vitest';
import type { MediaAttachmentDto, RecordTypeDto } from '@bridge/types';
import { recordChangeSchema } from '@bridge/schemas';
import { filterItems, series, type Item } from '@renderer/features/records/model';

const type: RecordTypeDto = {
  id: 'run',
  name: '跑步',
  description: '',
  archived: false,
  source_kind: 'manual',
  sort_order: 1,
  sync_seq: 1,
  color: '#417155',
  icon: 'Footprints',
  fields: [
    {
      field_key: 'distance',
      display_name: '距离',
      kind: 'float',
      active: true,
      highlight: true,
      unit: 'km',
    },
  ],
};
function sample(day: number, hour: number, distance: number): Item {
  return {
    entry: {
      id: String(hour),
      type_id: 'run',
      occurred_at: new Date(2026, 11, day, hour).toISOString().replace('Z', '000Z'),
      source_kind: 'manual',
      sync_seq: 2,
      fields: { distance, place: 'West Park' },
      value_snapshot: '',
      content_md: '沿河',
    },
    type,
    media: [],
  };
}
describe('custom records', () => {
  it('matches text fields, Markdown and transcripts within inclusive local dates', () => {
    const item = sample(15, 0, 0);
    item.media = [{ transcript_text: '听雨' } as MediaAttachmentDto];
    for (const term of ['park', '沿河', '听雨']) {
      expect(filterItems([item], term, '2026-12-15', '2026-12-15')).toEqual([item]);
      expect(filterItems([item], term, '', '2026-12-14')).toEqual([]);
    }
  });
  it('sorts independent of feed direction and keeps zero across both daily aggregates', () => {
    const rows = [sample(15, 19, 6), sample(15, 0, 0), sample(14, 23, 2.5)];
    expect(series(rows, 'distance', 'points').map((p) => p.value)).toEqual([2.5, 0, 6]);
    expect(series(rows, 'distance', 'sum').map((p) => p.value)).toEqual([2.5, 6]);
    expect(series(rows, 'distance', 'mean').map((p) => p.value)).toEqual([2.5, 3]);
    expect(series(rows, 'place', 'mean')).toEqual([]);
  });
  it('rejects arbitrary collections, traversal and unversioned deletes at the IPC boundary', () => {
    const input = {
      action: 'delete',
      id: 'abc',
      collection: 'entries',
      syncSeq: 2,
      expectedInstanceId: 'win#123456789abc',
      connectionGen: 1,
    };
    expect(recordChangeSchema.parse(input)).toEqual(input);
    for (const patch of [
      { id: '../x' },
      { collection: 'media' },
      { syncSeq: 0 },
      { connectionGen: -1 },
    ]) {
      expect(recordChangeSchema.safeParse({ ...input, ...patch }).success).toBe(false);
    }
  });
});
