import { afterEach, describe, expect, it, vi } from 'vitest';
import { helpCatalog, topicsAt } from '@renderer/shared/help/catalog';
import { helpPrompt } from '@renderer/shared/help/prompt';

const sample = (changes: Record<string, unknown> = {}) => JSON.stringify({
  id: 'example', title: '开发示例', category: '测试', slots: ['intro', 'page:sample'], text: '占位', ...changes,
});

afterEach(() => {
  vi.restoreAllMocks();
  localStorage.clear();
});

describe('bundled help', () => {
  it('adds and removes by declaration, reuses a topic, and keeps the stable id on rename', () => {
    const one = sample({ title: '改名', order: 2, slots: ['intro', 'page:changed', 'setting:sync'] });
    const two = sample({ id: 'another', order: 1 });
    const catalog = helpCatalog([one, two]);
    expect(topicsAt(catalog, 'intro').map(item => item.id)).toEqual(['another', 'example']);
    expect(topicsAt(catalog, 'page:changed')[0]).toMatchObject({ id: 'example', title: '改名' });
    expect(topicsAt(catalog, 'setting:sync')[0]).toBe(topicsAt(catalog, 'page:changed')[0]);
    expect(topicsAt(helpCatalog([two]), 'page:changed')).toEqual([]);
    expect(topicsAt(catalog, 'page:unknown')).toEqual([]);
  });

  it('ignores malformed, ambiguous, stale and unsupported content without affecting other topics', () => {
    const valid = sample({ id: 'good' });
    expect(helpCatalog(['{}', '{', sample(), sample(), sample({ id: 'bad slot' }),
      sample({ id: 'other', platforms: ['ios'] }), sample({ id: 'missing', title: ' ' }),
      sample({ id: 'bad', slots: ['setting:'] }), sample({ id: 'empty', text: ' ' }), valid,
    ]).map(item => item.id)).toEqual(['good']);
  });

  it.each([['png', 'image'], ['gif', 'gif'], ['mp4', 'video']])('resolves only bundled %s assets', (ext, kind) => {
    const file = 'sample.' + ext, media = { file, alt: '占位' };
    const assets = new Map([[file, 'bundled'], ['../' + file, 'invalid']]);
    const onlyMedia = sample({ text: undefined, media });
    expect(helpCatalog([onlyMedia], assets)[0]?.media).toEqual({ kind, url: 'bundled', alt: '占位' });
    expect(helpCatalog([onlyMedia])).toEqual([]);
    expect(helpCatalog([sample({ media })])[0]?.media).toBeUndefined();
    expect(helpCatalog([sample({ media: { file: '../' + file, alt: 'bad' } })], assets)[0]?.media).toBeUndefined();
  });

  it('claims only the first visible edition and persists an explicit opt-out across revisions', () => {
    const items = helpCatalog([sample()]);
    const later = helpCatalog([sample({ edition: 2 })]);
    expect(helpPrompt().claim([])).toBe(false);
    expect(localStorage.length).toBe(0);
    expect(helpPrompt().claim(items)).toBe(true);
    expect(helpPrompt().claim(items)).toBe(false);
    expect(helpPrompt().setMuted(true)).toBe(true);
    expect(helpPrompt().claim(later)).toBe(false);
    expect(helpPrompt(true).claim(items)).toBe(true);
    expect(helpPrompt().setMuted(false)).toBe(true);
    expect(helpPrompt().claim(later)).toBe(true);
    expect(helpPrompt().claim(items)).toBe(false);
  });

  it('stays quiet when local preferences are unavailable', () => {
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => { throw new Error('blocked'); });
    expect(helpPrompt().claim(helpCatalog([sample()]))).toBe(false);
  });
});
