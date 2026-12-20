import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { it, expect } from 'vitest';
import { handleHomeLayout } from '../../main/homeLayout';

it('isolates report periods from v1 home and accepts new namespaced cards without admitting content or paths', () => {
  const root = mkdtempSync(join(tmpdir(), 'lifeprism-canvas-'));
  const request = (cmd: object) => handleHomeLayout(root, 'one', { instanceId: 'one', ...cmd });
  const card = { kind: 'habits.summary', size: 's', id: 'example', options: { typeId: 'walk' } };
  const save = (view: string, widget: unknown) =>
    request({ view, action: 'save', layout: { version: 1, widgets: [widget] } });
  try {
    save('weekly', card);
    expect(request({ action: 'load', view: 'weekly' })?.widgets).toEqual([card]);
    for (const view of [undefined, 'home', 'daily', 'monthly'])
      expect(request({ action: 'load', view })).toBeNull();
    expect(() => save('../weekly', card)).toThrow();
    expect(() => save('weekly', { ...card, options: { typeId: '../secret' } })).toThrow();
    expect(() => save('weekly', { ...card, content_md: 'private' })).toThrow();
    expect(() => save('weekly', { ...card, options: { nested: {} } })).toThrow();
    expect(request({ action: 'load', view: 'weekly' })?.widgets).toEqual([card]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

it('isolates layouts and distinguishes a saved empty home from first use', () => {
  const root = mkdtempSync(join(tmpdir(), 'lifeprism-home-'));
  const load = (instanceId: string) => handleHomeLayout(root, instanceId, { action: 'load', instanceId });
  const config = { typeId: 'steps', mode: 'trend', field: 'steps', highlights: [], days: 7 };
  const card = { id: 'a', kind: 'record', size: 'm', config };
  const save = (widgets: unknown[]) =>
    handleHomeLayout(root, 'one', { action: 'save', instanceId: 'one', layout: { version: 1, widgets } });
  try {
    expect(load('one')).toBeNull();
    const widgets = [
      card,
      { ...card, id: 'b', config: { typeId: 'steps', mode: 'photos', days: 30, highlights: [] } },
    ];
    save(widgets);
    expect(load('two')).toBeNull();
    expect(() =>
      handleHomeLayout(root, 'two', {
        action: 'save',
        instanceId: 'one',
        layout: { version: 1, widgets: [] },
      }),
    ).toThrow();
    expect(() => save([card, card])).toThrow();
    expect(() => save([{ ...card, config: { ...config, field: undefined } }])).toThrow();
    expect(() => save([{ ...card, content_md: 'private' }])).toThrow();
    expect(load('one')?.widgets).toEqual(widgets);
    save([]);
    expect(load('one')?.widgets).toEqual([]);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
