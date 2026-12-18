import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { it, expect } from 'vitest';
import { handleHomeLayout } from '../../main/homeLayout';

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
