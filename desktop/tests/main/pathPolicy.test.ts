// @vitest-environment node
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import {
  resolveDesktopPathPolicy,
  UnsafePathPolicyError,
} from '../../main/pathPolicy';

describe('Desktop fail-closed path policy (P1-05)', () => {
  let sandboxRoot: string;
  let canonicalRoot: string;

  beforeEach(async () => {
    sandboxRoot = await mkdtemp(join(tmpdir(), 'lifeprism-policy-'));
    // Windows runners can expose an 8.3 TEMP alias. Keep the alias as input
    // and build expectations from the existing directory's real path.
    canonicalRoot = await realpath(sandboxRoot);
  });

  afterEach(async () => {
    await rm(sandboxRoot, { recursive: true, force: true });
  });

  it('defaults development mode strictly inside repo .local/', () => {
    const repoRoot = join(sandboxRoot, 'repo');
    const resolved = resolveDesktopPathPolicy({
      isPackaged: false,
      repoRoot,
      defaultPackagedUserData: join(sandboxRoot, 'AppData', 'Roaming', 'LifePrism'),
      env: {},
      homeDir: join(sandboxRoot, 'Users', 'alice'),
      osTempDir: join(sandboxRoot, 'tmp'),
    });
    expect(resolved.mode).toBe('development');
    const localRoot = join(canonicalRoot, 'repo', '.local');
    expect(resolved.dataDir).toBe(join(localRoot, 'desktop-dev'));
    expect(resolved.userDataDir).toBe(join(localRoot, 'electron-user-data'));
  });

  it('rejects development env overrides escaping repo .local/ or pointing to real OS AppData', () => {
    const repoRoot = join(sandboxRoot, 'repo');
    const fakeAppData = join(sandboxRoot, 'Users', 'alice', 'AppData', 'Roaming');

    expect(() =>
      resolveDesktopPathPolicy({
        isPackaged: false,
        repoRoot,
        defaultPackagedUserData: join(fakeAppData, 'LifePrism'),
        env: {
          APPDATA: fakeAppData,
          LIFEPRISM_DATA_DIR: join(sandboxRoot, 'outside-dir'),
        },
        homeDir: join(sandboxRoot, 'Users', 'alice'),
        osTempDir: join(sandboxRoot, 'tmp'),
      }),
    ).toThrow(UnsafePathPolicyError);

    expect(() =>
      resolveDesktopPathPolicy({
        isPackaged: false,
        repoRoot,
        defaultPackagedUserData: join(fakeAppData, 'LifePrism'),
        env: {
          APPDATA: fakeAppData,
          LIFEPRISM_USER_DATA_DIR: join(fakeAppData, 'lifeprism-desktop'),
        },
        homeDir: join(sandboxRoot, 'Users', 'alice'),
        osTempDir: join(sandboxRoot, 'tmp'),
      }),
    ).toThrow(UnsafePathPolicyError);
  });

  it('rejects test mode without isolated subdirs or when pointing to real OS user data', () => {
    const repoRoot = join(sandboxRoot, 'repo');
    const fakeAppData = join(sandboxRoot, 'Users', 'alice', 'AppData', 'Roaming');
    const fakeTmp = join(sandboxRoot, 'tmp');

    expect(() =>
      resolveDesktopPathPolicy({
        isPackaged: false,
        repoRoot,
        defaultPackagedUserData: join(fakeAppData, 'LifePrism'),
        env: { LIFEPRISM_TEST_MODE: '1' },
        homeDir: join(sandboxRoot, 'Users', 'alice'),
        osTempDir: fakeTmp,
      }),
    ).toThrow(UnsafePathPolicyError);

    expect(() =>
      resolveDesktopPathPolicy({
        isPackaged: false,
        repoRoot,
        defaultPackagedUserData: join(fakeAppData, 'LifePrism'),
        env: {
          APPDATA: fakeAppData,
          LIFEPRISM_TEST_MODE: '1',
          LIFEPRISM_DATA_DIR: join(fakeAppData, 'LifePrism', 'data'),
          LIFEPRISM_USER_DATA_DIR: join(fakeTmp, 'u'),
        },
        homeDir: join(sandboxRoot, 'Users', 'alice'),
        osTempDir: fakeTmp,
      }),
    ).toThrow(UnsafePathPolicyError);

    const validTest = resolveDesktopPathPolicy({
      isPackaged: false,
      repoRoot,
      defaultPackagedUserData: join(fakeAppData, 'LifePrism'),
      env: {
        APPDATA: fakeAppData,
        LIFEPRISM_TEST_MODE: '1',
        LIFEPRISM_DATA_DIR: join(fakeTmp, 'run1', 'data'),
        LIFEPRISM_USER_DATA_DIR: join(fakeTmp, 'run1', 'userData'),
      },
      homeDir: join(sandboxRoot, 'Users', 'alice'),
      osTempDir: fakeTmp,
    });
    expect(validTest.mode).toBe('test');
    const runRoot = join(canonicalRoot, 'tmp', 'run1');
    expect(validTest.dataDir).toBe(join(runRoot, 'data'));
    expect(validTest.userDataDir).toBe(join(runRoot, 'userData'));
  });
});
