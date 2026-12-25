import { describe, expect, it } from 'vitest';
import type { MediaAttachmentDto, RecordEntryDto, RecordTypeDto } from '@bridge/types';
import type { RecordConfig } from '@bridge/home';
import { arrange, moveWidget } from '@renderer/features/canvas/layout';
import { appCatalog } from '@renderer/app/catalog';
import { defaultWidgets as defaults } from '@renderer/shared/widgets';
import {
  entryPhotos,
  isPurePhotoRecord,
  recordsInRange,
  recentPhotos,
} from '@renderer/features/records/home/records';

const defaultWidgets = () => defaults([...appCatalog.widgets.values()], 'home');

describe('home placement', () => {
  it('keeps a wide diary, recent timeline and half-width summaries including sync widget even at 500px', () => {
    const items = defaultWidgets();
    expect(items.map((w) => w.kind)).toEqual([
      'diary',
      'activity.timeline',
      'mood',
      'activity',
      'record',
      'settings.sync',
    ]);
    const large = arrange(items, 920);
    expect(large.cells.get('activity.timeline')).toEqual({ area: '2 / 1 / span 1 / span 2', tall: 1 });
    expect(large.cells.get('activity')).toEqual({ area: '3 / 2 / span 3 / span 1', tall: 3 });
    expect(large.cells.get('settings.sync')).toEqual({ area: '5 / 1 / span 1 / span 1', tall: 1 });
    const small = arrange(items, 464);
    expect(small.cells.get('diary')?.area).toBe('1 / 1 / span 1 / span 2');
    expect(small.cells.get('activity.timeline')?.area).toBe('2 / 1 / span 1 / span 2');
    expect(small.cells.get('mood')?.area).toBe('3 / 1 / span 1 / span 1');
    expect(small.cells.get('record')?.area).toBe('3 / 2 / span 1 / span 1');
    expect(small.cells.get('activity')?.area).toBe('4 / 1 / span 1 / span 2');
    expect(small.cells.get('settings.sync')?.area).toBe('5 / 1 / span 1 / span 1');
    expect(items).toEqual(defaultWidgets());
  });
  it('moves cards immutably and keeps repeated record types distinct', () => {
    const original = defaultWidgets();
    const copy = moveWidget(
      [...original, { id: 'another', kind: 'record', size: 's', config: null }],
      3,
      2,
    );
    expect(copy.map((w) => w.id)).toEqual([
      'diary',
      'activity.timeline',
      'activity',
      'mood',
      'record',
      'settings.sync',
      'another',
    ]);
    expect(arrange(copy, 900).cells.get('activity')?.tall).toBe(3);
    expect(arrange(copy, 900).cells.size).toBe(7);
    expect(original).toEqual(defaultWidgets());
  });
});

const type: RecordTypeDto = {
  id: 'type',
  source_kind: 'manual',
  archived: false,
  fields: [],
  name: '步行',
  description: '',
  icon: 'Leaf',
  color: '#000000',
  sort_order: 0,
  sync_seq: 1,
};
const config: RecordConfig = {
  typeId: type.id,
  days: 7,
  highlights: [],
  mode: 'trend',
  field: 'distance',
};
const entry = (day: number, fields: RecordEntryDto['fields']): RecordEntryDto => ({
  id: 'r' + day,
  source_kind: 'manual',
  type_id: type.id,
  fields,
  occurred_at: new Date(2026, 11, day, 0, 0).toISOString(),
  content_md: '',
  sync_seq: 1,
  value_snapshot: '',
});
describe('custom home records', () => {
  it('uses local calendar dates, ignoring missing numbers, different sources and other types but preserving zero', () => {
    const entries = [
      entry(10, { distance: 8 }),
      entry(11, { distance: 6 }),
      entry(17, {}),
      entry(16, { distance: 0 }),
      entry(18, { distance: 9 }),
      { ...entry(13, { distance: 2 }), source_kind: 'external' as const },
      { ...entry(14, { distance: 1 }), type_id: 'another' },
    ];
    expect(recordsInRange(entries, type, config, '2026-12-17').map((x) => x.id)).toEqual(['r16', 'r11']);
    expect(
      recordsInRange(entries, type, { ...config, mode: 'recent' }, '2026-12-17').map((x) => x.id),
    ).toEqual(['r17', 'r16', 'r11']);
  });
  it('selects only photos belonging to the visible entries, most recent entry first', () => {
    const photo = (id: string, owner_id: string, sort_order = 0) =>
      ({
        id,
        owner_type: 'custom_record',
        owner_id,
        sort_order,
        media_kind: 'image',
      }) as MediaAttachmentDto;
    const visible = [entry(17, {}), entry(14, {})];
    expect(
      recentPhotos(visible, [
        photo('a', 'r14'),
        photo('b', 'r17', 1),
        photo('c', 'r17'),
        photo('d', 'r11'),
        { ...photo('v', 'r17'), media_kind: 'video' },
        { ...photo('deleted', 'r17'), deleted_at: '2026-12-17' },
        photo('e', 'r14', 2),
      ]).map((p) => p.id),
    ).toEqual(['c', 'b', 'a']);
  });
  it('extracts per-entry active image attachments sorted by sort_order and detects pure-photo records', () => {
    const photo = (id: string, owner_id: string, sort_order = 0) =>
      ({
        id,
        owner_type: 'custom_record',
        owner_id,
        sort_order,
        media_kind: 'image',
      }) as MediaAttachmentDto;
    const all: MediaAttachmentDto[] = [
      photo('p2', 'r17', 2),
      photo('p0', 'r17', 0),
      photo('other', 'r14', 0),
      { ...photo('vid', 'r17', 1), media_kind: 'video' },
      { ...photo('del', 'r17', 0), deleted_at: '2026-12-17' },
    ];
    const r17Photos = entryPhotos('r17', all);
    expect(r17Photos.map((p) => p.id)).toEqual(['p0', 'p2']);
    expect(isPurePhotoRecord(entry(17, {}), r17Photos, 'recent')).toBe(true);
    expect(isPurePhotoRecord(entry(17, {}), r17Photos, 'trend')).toBe(false);
    expect(isPurePhotoRecord({ ...entry(17, {}), content_md: '有正文' }, r17Photos, 'recent')).toBe(false);
    expect(isPurePhotoRecord(entry(17, {}), [], 'recent')).toBe(false);
  });
});
