// @vitest-environment node
import { renameSync } from 'node:fs';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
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

it('rolls back a failed opt-in and stops the worker on disable', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lifeprism-switch-'));
  assertNotRealUserDataPath(dir, 'transfer preferences');
  try {
    const prefs = new ShellPreferences(dir, false);
    const backend = { getStatus: () => ({ state: 'ready' }) } as BackendProcessManager;
    const change = vi.fn().mockRejectedValueOnce(new Error('offline')).mockResolvedValue(undefined);
    await expect(prefs.update('transfer', true, backend, change)).rejects.toThrow('offline');
    expect(new ShellPreferences(dir, false).flags.transfer).toBe(false);
    await prefs.update('transfer', true, backend, change);
    await prefs.update('transfer', false, backend, change);
    expect(change.mock.calls).toEqual([[true], [false], [true], [false]]);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

it('keeps personal transfer opt-in across restarts without restarting sync or removing history', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'lifeprism-transfer-prefs-'));
  assertNotRealUserDataPath(dir, 'transfer preferences test');
  const backend = { reconfigure: vi.fn() } as unknown as BackendProcessManager;
  try {
    expect(new ShellPreferences(dir, false).read().transfer).toBe(false);
    const old = { tray: false, sync: true, mirror: false, developer: true };
    await writeFile(join(dir, 'shell-preferences.json'), JSON.stringify(old));
    const history = join(dir, 'transfer-history');
    await writeFile(history, 'synthetic');
    const prefs = new ShellPreferences(dir, false);
    expect(prefs.flags).toEqual({ ...old, transfer: false });
    await prefs.update('transfer', true, backend);
    const restarted = new ShellPreferences(dir, false);
    expect(restarted.flags).toEqual({ ...old, transfer: true });
    await restarted.update('transfer', false, backend);
    expect(new ShellPreferences(dir, false).flags).toEqual({ ...old, transfer: false });
    expect(backend.reconfigure).not.toHaveBeenCalled();
    expect(await readFile(history, 'utf8')).toBe('synthetic');
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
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
      transfer: false,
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
