// @vitest-environment node
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { expect, it, vi } from 'vitest';
import { ShellPreferences } from '../../main/shellPreferences';
import { assertNotRealUserDataPath } from '../../main/pathPolicy';
import type { BackendProcessManager } from '../../main/backendProcess';

vi.mock('electron', () => ({ app: {} }));

it('persists tray locally and restores previous settings on failed service restart', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lifeprism-preferences-'));
  assertNotRealUserDataPath(dir, 'settings test');
  try {
    const prefs = new ShellPreferences(dir, false);
    const reconfigure = vi
      .fn()
      .mockResolvedValueOnce({ state: 'error' })
      .mockResolvedValueOnce({ state: 'ready', syncEnabled: false, mirrorEnabled: true })
      .mockResolvedValueOnce({ state: 'ready', syncEnabled: false, mirrorEnabled: false });
    const backend = { reconfigure } as unknown as BackendProcessManager;
    await expect(prefs.update('autostart', true, backend)).rejects.toThrow(/安装版/);
    await prefs.update('tray', false, backend);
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
    });
    await prefs.update('mirror', false, backend);
    expect(new ShellPreferences(dir, false).flags.mirror).toBe(false);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
