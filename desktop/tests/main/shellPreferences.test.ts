// @vitest-environment node
import { renameSync } from 'node:fs';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { expect, it, vi } from 'vitest';
import { ShellPreferences } from '../../main/shellPreferences';
import { assertNotRealUserDataPath } from '../../main/pathPolicy';
import type { BackendProcessManager } from '../../main/backendProcess';

vi.mock('electron', () => ({ app: {} }));
vi.mock('node:fs', async (load) => {
  const fs = await load<typeof import('node:fs')>();
  return { ...fs, renameSync: vi.fn(fs.renameSync) };
});

it('handles a transient Windows lock while saving developer mode and preserves prior settings on failure', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lifeprism-developer-'));
  assertNotRealUserDataPath(dir, 'developer preferences test');
  const rename = vi.mocked(renameSync);
  const backend = { reconfigure: vi.fn() } as unknown as BackendProcessManager;
  try {
    const prefs = new ShellPreferences(dir, false);
    rename.mockImplementationOnce(() => {
      throw Object.assign(new Error('locked'), { code: 'EPERM' });
    });
    await prefs.update('developer', true, backend);
    expect(new ShellPreferences(dir, false).flags.developer).toBe(true);
    rename.mockImplementationOnce(() => {
      throw Object.assign(new Error('full'), { code: 'ENOSPC' });
    });
    await expect(prefs.update('developer', false, backend)).rejects.toThrow('full');
    expect(prefs.flags.developer).toBe(true);
    expect(new ShellPreferences(dir, false).flags.developer).toBe(true);
    expect(backend.reconfigure).not.toHaveBeenCalled();
  } finally {
    rename.mockReset();
    await rm(dir, { recursive: true, force: true });
  }
});

it('persists tray locally and restores previous settings on failed service restart', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lifeprism-preferences-'));
  assertNotRealUserDataPath(dir, 'settings test');
  try {
    await writeFile(
      join(dir, 'shell-preferences.json'),
      JSON.stringify({ tray: true, sync: false, mirror: true }),
    );
    const prefs = new ShellPreferences(dir, false);
    expect(prefs.flags.developer).toBe(false);
    const reconfigure = vi
      .fn()
      .mockResolvedValueOnce({ state: 'error' })
      .mockResolvedValueOnce({ state: 'ready', syncEnabled: false, mirrorEnabled: true })
      .mockResolvedValueOnce({ state: 'ready', syncEnabled: false, mirrorEnabled: false });
    const backend = { reconfigure } as unknown as BackendProcessManager;
    await expect(prefs.update('autostart', true, backend)).rejects.toThrow(/安装版/);
    await prefs.update('tray', false, backend);
    await prefs.update('developer', true, backend);
    expect(reconfigure).not.toHaveBeenCalled();
    await expect(prefs.update('sync', true, backend)).rejects.toThrow(/恢复/);
    expect(reconfigure.mock.calls).toEqual([
      [true, true],
      [false, true],
    ]);
    expect(new ShellPreferences(dir, false).flags).toEqual({
      tray: false,
      sync: false,
      mirror: true,
      developer: true,
    });
    await prefs.update('mirror', false, backend);
    expect(new ShellPreferences(dir, false).flags.mirror).toBe(false);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
