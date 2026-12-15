import { existsSync, realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, isAbsolute, join, normalize, parse, resolve, sep } from 'node:path';

export type DesktopRuntimeMode = 'development' | 'test' | 'packaged';

export class UnsafePathPolicyError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'UnsafePathPolicyError';
  }
}

export interface PathPolicyOptions {
  isPackaged: boolean;
  repoRoot: string;
  defaultPackagedUserData: string;
  env?: NodeJS.ProcessEnv;
  homeDir?: string;
  osTempDir?: string;
  platform?: NodeJS.Platform;
}

export interface ResolvedDesktopPaths {
  mode: DesktopRuntimeMode;
  dataDir: string;
  userDataDir: string;
  draftsDir: string;
}

const PROTECTED_APP_NAMES = [
  'LifePrism',
  'LifePrism-Desktop',
  'LifeWatch-AI',
  'LifeWatch',
  'lifeprism',
  'lifeprism-desktop',
  'lifewatch-ai',
  'lifewatch',
] as const;

function stripWinExtendedPrefix(raw: string): string {
  if (raw.startsWith('\\\\?\\UNC\\') || raw.startsWith('\\\\?\\unc\\')) {
    return `\\\\${raw.slice(8)}`;
  }
  if (raw.startsWith('\\\\?\\')) {
    return raw.slice(4);
  }
  return raw;
}

/**
 * Resolves symlinks / Windows Junctions on the deepest existing ancestor so non-existent
 * leaf directories cannot bypass containment checks via a symlinked parent directory.
 */
export function resolveCanonicalPath(rawPath: string, baseDir?: string): string {
  const cleaned = stripWinExtendedPrefix(rawPath.trim());
  const abs = isAbsolute(cleaned) ? normalize(cleaned) : resolve(baseDir ?? process.cwd(), cleaned);
  const trailing: string[] = [];
  let cursor = abs;

  while (!existsSync(cursor)) {
    const parent = dirname(cursor);
    if (parent === cursor) {
      break;
    }
    trailing.unshift(cursor.slice(parent.length).replace(/^[\\/]+/, ''));
    cursor = parent;
  }

  let resolvedAncestor = cursor;
  if (existsSync(cursor)) {
    try {
      resolvedAncestor = stripWinExtendedPrefix(realpathSync.native(cursor));
    } catch {
      resolvedAncestor = cursor;
    }
  }
  return normalize(trailing.length > 0 ? join(resolvedAncestor, ...trailing) : resolvedAncestor);
}

export function canonicalPathKey(
  rawPath: string,
  baseDir?: string,
  platform: NodeJS.Platform = process.platform,
): string {
  const canonical = resolveCanonicalPath(rawPath, baseDir);
  return platform === 'win32' || platform === 'darwin' ? canonical.toLowerCase() : canonical;
}

function isSameOrChildKey(candidateKey: string, rootKey: string): boolean {
  if (candidateKey === rootKey) return true;
  const prefix = rootKey.endsWith(sep) ? rootKey : `${rootKey}${sep}`;
  return candidateKey.startsWith(prefix);
}

function getProtectedRealUserRoots(
  env: NodeJS.ProcessEnv,
  homeDir: string,
): { subtrees: string[]; exactBases: string[] } {
  const subtrees: string[] = [];
  const exactBases: string[] = [];

  for (const key of ['APPDATA', 'LOCALAPPDATA', 'XDG_DATA_HOME'] as const) {
    const val = env[key]?.trim();
    if (val) {
      exactBases.push(val);
      for (const appName of PROTECTED_APP_NAMES) {
        subtrees.push(join(val, appName));
      }
    }
  }

  const standardBases = [
    join(homeDir, 'AppData', 'Roaming'),
    join(homeDir, 'AppData', 'Local'),
    join(homeDir, 'Library', 'Application Support'),
    join(homeDir, '.local', 'share'),
  ];
  for (const base of standardBases) {
    exactBases.push(base);
    for (const appName of PROTECTED_APP_NAMES) {
      subtrees.push(join(base, appName));
    }
  }

  return { subtrees, exactBases };
}

export function assertNotRealUserDataPath(
  candidatePath: string,
  label: string,
  options?: {
    env?: NodeJS.ProcessEnv;
    homeDir?: string;
    platform?: NodeJS.Platform;
    baseDir?: string;
  },
): string {
  const env = options?.env ?? process.env;
  const homeDir = options?.homeDir ?? homedir();
  const platform = options?.platform ?? process.platform;
  const canonical = resolveCanonicalPath(candidatePath, options?.baseDir);
  const candidateKey = canonicalPathKey(canonical, undefined, platform);
  const { subtrees, exactBases } = getProtectedRealUserRoots(env, homeDir);

  for (const root of subtrees) {
    if (isSameOrChildKey(candidateKey, canonicalPathKey(root, undefined, platform))) {
      throw new UnsafePathPolicyError(
        `Refusing ${label} inside protected real OS user data directory: ${canonical}`,
      );
    }
  }
  for (const base of exactBases) {
    if (candidateKey === canonicalPathKey(base, undefined, platform)) {
      throw new UnsafePathPolicyError(
        `Refusing bare OS user data root for ${label}: ${canonical}`,
      );
    }
  }
  const homeKey = canonicalPathKey(homeDir, undefined, platform);
  const rootDrive = parse(canonical).root;
  if (candidateKey === homeKey || candidateKey === canonicalPathKey(rootDrive, undefined, platform)) {
    throw new UnsafePathPolicyError(`Refusing overly broad root path for ${label}: ${canonical}`);
  }
  return canonical;
}

export function resolveDesktopPathPolicy(options: PathPolicyOptions): ResolvedDesktopPaths {
  const env = options.env ?? process.env;
  const homeDir = options.homeDir ?? homedir();
  const osTempDir = options.osTempDir ?? tmpdir();
  const platform = options.platform ?? process.platform;
  const canonicalRepoRoot = resolveCanonicalPath(options.repoRoot);

  const mode: DesktopRuntimeMode = options.isPackaged
    ? 'packaged'
    : env.LIFEPRISM_TEST_MODE === '1' || env.VITEST === 'true'
      ? 'test'
      : 'development';

  const envDataDir = env.LIFEPRISM_DATA_DIR?.trim() || '';
  const envUserDataDir = env.LIFEPRISM_USER_DATA_DIR?.trim() || '';

  if (mode === 'packaged') {
    const userDataDir = resolveCanonicalPath(options.defaultPackagedUserData);
    const dataDir = envDataDir
      ? resolveCanonicalPath(envDataDir, userDataDir)
      : resolveCanonicalPath(join(userDataDir, 'data'));
    return {
      mode,
      dataDir,
      userDataDir,
      draftsDir: join(dataDir, 'desktop_drafts'),
    };
  }

  if (mode === 'development') {
    const allowedDevRoot = resolveCanonicalPath(join(canonicalRepoRoot, '.local'));
    const allowedDevKey = canonicalPathKey(allowedDevRoot, undefined, platform);

    const rawDataDir = envDataDir || join(allowedDevRoot, 'desktop-dev');
    const rawUserDataDir = envUserDataDir || join(allowedDevRoot, 'electron-user-data');

    const dataDir = assertNotRealUserDataPath(rawDataDir, 'LIFEPRISM_DATA_DIR (dev)', {
      env,
      homeDir,
      platform,
      baseDir: canonicalRepoRoot,
    });
    const userDataDir = assertNotRealUserDataPath(rawUserDataDir, 'LIFEPRISM_USER_DATA_DIR (dev)', {
      env,
      homeDir,
      platform,
      baseDir: canonicalRepoRoot,
    });

    if (!isSameOrChildKey(canonicalPathKey(dataDir, undefined, platform), allowedDevKey)) {
      throw new UnsafePathPolicyError(
        `Development dataDir MUST stay inside repo .local/ (${allowedDevRoot}), got: ${dataDir}`,
      );
    }
    if (!isSameOrChildKey(canonicalPathKey(userDataDir, undefined, platform), allowedDevKey)) {
      throw new UnsafePathPolicyError(
        `Development userDataDir MUST stay inside repo .local/ (${allowedDevRoot}), got: ${userDataDir}`,
      );
    }

    return {
      mode,
      dataDir,
      userDataDir,
      draftsDir: join(dataDir, 'desktop_drafts'),
    };
  }

  // Test mode: require explicit isolated temp paths, strictly outside real OS user data.
  if (!envDataDir || !envUserDataDir) {
    throw new UnsafePathPolicyError(
      'Test mode requires explicit LIFEPRISM_DATA_DIR and LIFEPRISM_USER_DATA_DIR in an isolated temp directory',
    );
  }
  const canonicalTempRoot = resolveCanonicalPath(osTempDir);
  const tempRootKey = canonicalPathKey(canonicalTempRoot, undefined, platform);

  const dataDir = assertNotRealUserDataPath(envDataDir, 'LIFEPRISM_DATA_DIR (test)', {
    env,
    homeDir,
    platform,
    baseDir: canonicalTempRoot,
  });
  const userDataDir = assertNotRealUserDataPath(envUserDataDir, 'LIFEPRISM_USER_DATA_DIR (test)', {
    env,
    homeDir,
    platform,
    baseDir: canonicalTempRoot,
  });

  if (canonicalPathKey(dataDir, undefined, platform) === tempRootKey) {
    throw new UnsafePathPolicyError('Test dataDir must be a dedicated subdirectory, not bare OS tmpdir');
  }
  if (canonicalPathKey(userDataDir, undefined, platform) === tempRootKey) {
    throw new UnsafePathPolicyError(
      'Test userDataDir must be a dedicated subdirectory, not bare OS tmpdir',
    );
  }

  return {
    mode,
    dataDir,
    userDataDir,
    draftsDir: join(dataDir, 'desktop_drafts'),
  };
}
