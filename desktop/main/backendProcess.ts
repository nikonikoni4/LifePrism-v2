import { spawn, type ChildProcess } from 'node:child_process';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { backendHealthResponseSchema } from '@bridge/schemas';
import type { BackendHealthDto, BackendStatusDto } from '@bridge/types';

export interface ActiveBackendConnection {
  connectionGen: number;
  instanceId: string;
  localUrl: string;
  localPort: number;
  localApiToken: string;
  mirrorEnabled: boolean;
  syncEnabled: boolean;
}

interface ReadyHandshakePayload {
  event: string;
  instance_id: string;
  local_url: string;
  local_port: number;
  local_api_token: string;
  sync_enabled?: boolean;
}

interface ManagedChild {
  readonly child: ChildProcess;
  readonly connectionGen: number;
  readonly stopEpochAtLaunch: number;
  exited: boolean;
  exitCode: number | null;
  exitSignal: NodeJS.Signals | null;
  processError: Error | null;
  stdinShutdownSent: boolean;
  lastStderrSummary: string;
  readonly exitPromise: Promise<void>;
}

const LOOPBACK_HOSTS = new Set(['127.0.0.1', 'localhost', '::1', '[::1]']);
const STARTUP_TIMEOUT_MS = 15_000;
const SHUTDOWN_TIMEOUT_MS = 6_000;
const SIGTERM_WAIT_MS = 1_500;
const SIGKILL_CONFIRM_MS = 500;
const AUTO_RESTART_WINDOW_MS = 30_000;

function isLoopbackUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    return parsed.protocol === 'http:' && LOOPBACK_HOSTS.has(parsed.hostname.toLowerCase());
  } catch {
    return false;
  }
}

function resolvePythonExecutable(repoRoot: string): { command: string; prefixArgs: string[] } {
  const override = process.env.LIFEPRISM_BACKEND_PYTHON?.trim();
  if (override) {
    return { command: override, prefixArgs: ['-m', 'lifeprism'] };
  }
  const winVenv = resolve(repoRoot, 'backend', '.venv', 'Scripts', 'python.exe');
  if (existsSync(winVenv)) {
    return { command: winVenv, prefixArgs: ['-m', 'lifeprism'] };
  }
  const posixVenv = resolve(repoRoot, 'backend', '.venv', 'bin', 'python');
  if (existsSync(posixVenv)) {
    return { command: posixVenv, prefixArgs: ['-m', 'lifeprism'] };
  }
  return {
    command: 'uv',
    prefixArgs: ['--directory', resolve(repoRoot, 'backend'), 'run', 'python', '-m', 'lifeprism'],
  };
}

export class BackendProcessManager {
  private readonly repoRoot: string;
  private readonly dataDir: string;
  private enableSyncHost: boolean;
  private enableDiaryMirror: boolean;
  private readonly onStatusChange: (status: BackendStatusDto) => void;

  private managed: ManagedChild | null = null;
  private active: ActiveBackendConnection | null = null;
  private connectionGen = 0;
  private stopEpoch = 0;
  private status: BackendStatusDto;
  private lastAutoRestartAt = 0;
  private lifecycleChain: Promise<void> = Promise.resolve();

  constructor(options: {
    repoRoot: string;
    dataDir: string;
    enableSyncHost?: boolean;
    enableDiaryMirror?: boolean;
    onStatusChange: (status: BackendStatusDto) => void;
  }) {
    this.repoRoot = options.repoRoot;
    this.dataDir = options.dataDir;
    this.enableSyncHost = options.enableSyncHost ?? false;
    this.enableDiaryMirror = options.enableDiaryMirror ?? true;
    this.onStatusChange = options.onStatusChange;
    this.status = {
      state: 'starting',
      connectionGen: 0,
      instanceId: null,
      mirrorEnabled: this.enableDiaryMirror,
      syncEnabled: this.enableSyncHost,
      errorCode: null,
      errorDetail: null,
    };
  }

  getStatus(): BackendStatusDto {
    return { ...this.status };
  }

  getDataDir(): string {
    return this.dataDir;
  }

  getActiveConnection(): ActiveBackendConnection | null {
    return this.active ? { ...this.active } : null;
  }

  private emitStatus(next: BackendStatusDto): void {
    this.status = next;
    this.onStatusChange({ ...next });
  }

  private enqueueLifecycle<T>(task: () => Promise<T>): Promise<T> {
    const run = this.lifecycleChain.catch(() => {}).then(task);
    this.lifecycleChain = run.then(
      () => undefined,
      () => undefined,
    );
    return run;
  }

  start(): Promise<BackendStatusDto> {
    const requestedEpoch = this.stopEpoch;
    return this.enqueueLifecycle(() => this.startInternal(requestedEpoch));
  }

  reconfigure(sync: boolean, mirror: boolean): Promise<BackendStatusDto> {
    this.enableSyncHost = sync;
    this.enableDiaryMirror = mirror;
    return this.restart();
  }

  restart(): Promise<BackendStatusDto> {
    const requestedEpoch = this.stopEpoch;
    return this.enqueueLifecycle(async () => {
      if (this.stopEpoch !== requestedEpoch) {
        return this.getStatus();
      }
      const stoppedOk = await this.stopInternal(false);
      if (!stoppedOk || this.stopEpoch !== requestedEpoch) {
        return this.getStatus();
      }
      this.emitStatus({
        state: 'restarting',
        connectionGen: this.connectionGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: this.enableSyncHost,
        errorCode: null,
        errorDetail: null,
      });
      return this.startInternal(requestedEpoch);
    });
  }

  stop(): Promise<void> {
    // Advance stopEpoch immediately so any in-flight start/restart/auto-restart aborts cleanly!
    this.stopEpoch += 1;
    // Also nudge any currently running child toward graceful exit immediately without double-writing stdin.
    if (this.managed && !this.managed.exited) {
      this.requestGracefulStdinShutdown(this.managed);
    }
    return this.enqueueLifecycle(async () => {
      await this.stopInternal(true);
    });
  }

  private attachManagedChild(
    spawned: ChildProcess,
    connectionGen: number,
    stopEpochAtLaunch: number,
  ): ManagedChild {
    let resolveExit!: () => void;
    const exitPromise = new Promise<void>((resolveDone) => {
      resolveExit = resolveDone;
    });

    const managed: ManagedChild = {
      child: spawned,
      connectionGen,
      stopEpochAtLaunch,
      exited: spawned.exitCode !== null,
      exitCode: spawned.exitCode,
      exitSignal: null,
      processError: null,
      stdinShutdownSent: false,
      lastStderrSummary: '',
      exitPromise,
    };

    if (spawned.stdin) {
      spawned.stdin.on('error', () => {
        // Swallow EPIPE/broken-pipe when child exits during shutdown write.
      });
    }

    if (spawned.stderr) {
      const errRl = createInterface({ input: spawned.stderr });
      errRl.on('line', (line) => {
        const trimmed = line.trim();
        if (trimmed) {
          managed.lastStderrSummary = trimmed.slice(0, 240);
        }
      });
    }

    spawned.once('error', (err) => {
      managed.processError = err;
    });

    spawned.once('exit', (code, signal) => {
      managed.exited = true;
      managed.exitCode = code;
      managed.exitSignal = signal;
      resolveExit();
      this.handleChildExited(managed);
    });

    if (managed.exited) {
      resolveExit();
    }

    return managed;
  }

  private handleChildExited(managed: ManagedChild): void {
    const wasActive = this.active?.connectionGen === managed.connectionGen;
    if (this.managed === managed) {
      this.managed = null;
    }
    if (wasActive) {
      this.active = null;
    }

    // Only trigger post-ready unexpected-exit handling if this child had actually reached ready
    // AND no stop() has been requested since it launched.
    if (!wasActive) {
      return;
    }
    if (this.stopEpoch !== managed.stopEpochAtLaunch) {
      return;
    }

    const now = Date.now();
    const canAutoRestart = now - this.lastAutoRestartAt > AUTO_RESTART_WINDOW_MS;
    if (canAutoRestart) {
      this.lastAutoRestartAt = now;
      this.emitStatus({
        state: 'restarting',
        connectionGen: managed.connectionGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: false,
        errorCode: 'BACKEND_UNEXPECTED_EXIT',
        errorDetail: `本地后端意外退出（code=${String(managed.exitCode)}, signal=${String(managed.exitSignal)}），正在尝试重启一次`,
      });
      const retryEpoch = this.stopEpoch;
      void this.enqueueLifecycle(() => this.startInternal(retryEpoch));
    } else {
      this.emitStatus({
        state: 'error',
        connectionGen: managed.connectionGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: false,
        errorCode: 'BACKEND_CRASH_LOOP',
        errorDetail: `本地后端短时间内多次退出（code=${String(managed.exitCode)}），已停止自动重启，请点击重试`,
      });
    }
  }

  private async startInternal(requestedEpoch: number): Promise<BackendStatusDto> {
    if (this.stopEpoch !== requestedEpoch) {
      return this.getStatus();
    }
    if (this.active && this.managed && !this.managed.exited) {
      return this.getStatus();
    }

    const nextGen = this.connectionGen + 1;
    this.connectionGen = nextGen;
    this.active = null;
    this.emitStatus({
      state: 'starting',
      connectionGen: nextGen,
      instanceId: null,
      mirrorEnabled: this.enableDiaryMirror,
      syncEnabled: this.enableSyncHost,
      errorCode: null,
      errorDetail: null,
    });

    const { command, prefixArgs } = resolvePythonExecutable(this.repoRoot);
    const args = [
      ...prefixArgs,
      'serve',
      '--data-dir',
      this.dataDir,
      '--local-host',
      '127.0.0.1',
      '--local-port',
      '0',
      '--watch-stdin',
    ];
    if (!this.enableSyncHost) {
      args.push('--disable-sync-host', '--disable-mdns');
    }
    if (!this.enableDiaryMirror) {
      args.push('--disable-diary-mirror');
    }

    // Never inherit LIFEPRISM_LOCAL_API_TOKEN so backend always issues a fresh random session token.
    const childEnv: NodeJS.ProcessEnv = { ...process.env };
    delete childEnv.LIFEPRISM_LOCAL_API_TOKEN;
    childEnv.PYTHONIOENCODING = 'utf-8';
    childEnv.LIFEPRISM_DESKTOP_PID = String(process.pid);

    let spawned: ChildProcess;
    try {
      spawned = spawn(command, args, {
        cwd: resolve(this.repoRoot, 'backend'),
        env: childEnv,
        stdio: ['pipe', 'pipe', 'pipe'],
        windowsHide: true,
      });
    } catch {
      this.emitStatus({
        state: 'error',
        connectionGen: nextGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: false,
        errorCode: 'BACKEND_SPAWN_FAILED',
        errorDetail: '无法启动本地后端进程，请检查 Python 环境配置',
      });
      return this.getStatus();
    }

    const managed = this.attachManagedChild(spawned, nextGen, requestedEpoch);
    this.managed = managed;

    const failStartup = async (errorCode: string, errorDetail: string): Promise<BackendStatusDto> => {
      await this.terminateOwnedChild(managed);
      if (this.managed === managed && managed.exited) {
        this.managed = null;
      }
      if (this.stopEpoch !== requestedEpoch) {
        return this.getStatus();
      }
      this.emitStatus({
        state: 'error',
        connectionGen: nextGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: false,
        errorCode,
        errorDetail,
      });
      return this.getStatus();
    };

    let handshake: ReadyHandshakePayload;
    try {
      handshake = await this.awaitReadyHandshake(managed);
    } catch (err) {
      const code = err instanceof Error ? err.message : 'BACKEND_HANDSHAKE_FAILED';
      return failStartup(code, managed.lastStderrSummary || '本地后端未在限定时间内完成握手');
    }

    if (this.stopEpoch !== requestedEpoch || managed.exited) {
      return failStartup(
        managed.exited ? `BACKEND_EXITED_EARLY_${String(managed.exitCode)}` : 'BACKEND_STARTUP_CANCELLED',
        '本地后端在健康检查前已退出或启动被取消',
      );
    }

    if (
      handshake.event !== 'ready' ||
      !handshake.instance_id ||
      !handshake.local_api_token ||
      !isLoopbackUrl(handshake.local_url)
    ) {
      return failStartup('INVALID_HANDSHAKE', '后端握手信息校验失败（非回环地址或缺少实例标识）');
    }

    let health: BackendHealthDto;
    try {
      health = await this.verifyHealth(handshake.local_url, handshake.local_api_token);
    } catch {
      return failStartup('HEALTH_CHECK_FAILED', '本地后端健康检查未通过');
    }

    // Re-check child liveness & stopEpoch AFTER health check completes (P1-07 / LC-04)!
    if (this.stopEpoch !== requestedEpoch || managed.exited || this.managed !== managed) {
      return failStartup(
        managed.exited
          ? `BACKEND_EXITED_DURING_VERIFY_${String(managed.exitCode)}`
          : 'BACKEND_STARTUP_CANCELLED',
        '本地后端在健康检查期间退出，拒绝进入就绪状态',
      );
    }

    if (health.instance_id !== handshake.instance_id) {
      return failStartup('INSTANCE_MISMATCH_ON_HANDSHAKE', '健康检查返回的实例 ID 与握手不一致');
    }

    const conn: ActiveBackendConnection = {
      connectionGen: nextGen,
      instanceId: handshake.instance_id,
      localUrl: handshake.local_url,
      localPort: handshake.local_port,
      localApiToken: handshake.local_api_token,
      mirrorEnabled: health.mirror_enabled,
      syncEnabled: Boolean(handshake.sync_enabled),
    };
    this.active = conn;

    this.emitStatus({
      state: 'ready',
      connectionGen: nextGen,
      instanceId: conn.instanceId,
      mirrorEnabled: conn.mirrorEnabled,
      syncEnabled: conn.syncEnabled,
      errorCode: null,
      errorDetail: null,
    });
    return this.getStatus();
  }

  private awaitReadyHandshake(managed: ManagedChild): Promise<ReadyHandshakePayload> {
    const { child } = managed;
    return new Promise((resolvePromise, rejectPromise) => {
      if (managed.exited) {
        rejectPromise(new Error(`BACKEND_EXITED_EARLY_${String(managed.exitCode)}`));
        return;
      }
      if (!child.stdout) {
        rejectPromise(new Error('NO_STDOUT'));
        return;
      }
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          cleanup();
          rejectPromise(new Error('HANDSHAKE_TIMEOUT'));
        }
      }, STARTUP_TIMEOUT_MS);

      const rl = createInterface({ input: child.stdout });
      const cleanup = () => {
        clearTimeout(timer);
        rl.close();
      };

      rl.on('line', (line) => {
        if (settled) return;
        const trimmed = line.trim();
        if (!trimmed) return;
        try {
          const parsed = JSON.parse(trimmed) as ReadyHandshakePayload;
          settled = true;
          cleanup();
          resolvePromise(parsed);
        } catch {
          settled = true;
          cleanup();
          rejectPromise(new Error('INVALID_HANDSHAKE_JSON'));
        }
      });

      void managed.exitPromise.then(() => {
        if (!settled) {
          settled = true;
          cleanup();
          rejectPromise(new Error(`BACKEND_EXITED_EARLY_${String(managed.exitCode)}`));
        }
      });

      child.once('error', () => {
        if (!settled) {
          settled = true;
          cleanup();
          rejectPromise(new Error('BACKEND_PROCESS_ERROR'));
        }
      });
    });
  }

  private async verifyHealth(localUrl: string, token: string): Promise<BackendHealthDto> {
    const resp = await fetch(`${localUrl}/api/v1/health`, {
      method: 'GET',
      headers: {
        'X-LifePrism-Token': token,
      },
      redirect: 'error',
      signal: AbortSignal.timeout(5_000),
    });
    if (!resp.ok) {
      throw new Error(`HEALTH_HTTP_${resp.status}`);
    }
    const raw = await resp.json();
    const parsed = backendHealthResponseSchema.safeParse(raw);
    if (!parsed.success) {
      throw new Error('HEALTH_INVALID_SCHEMA');
    }
    return parsed.data;
  }

  private requestGracefulStdinShutdown(managed: ManagedChild): void {
    if (managed.stdinShutdownSent || managed.exited) return;
    managed.stdinShutdownSent = true;
    try {
      const stdin = managed.child.stdin;
      if (stdin && !stdin.destroyed && !stdin.writableEnded) {
        stdin.write('shutdown\n');
        stdin.end();
      }
    } catch {
      // Ignore broken pipe; escalation timer handles child termination.
    }
  }

  /**
   * Returns `true` ONLY when child exit has actually been observed (P1-07 / LC-05).
   * Returns `false` if child refused to exit after graceful shutdown + SIGTERM + SIGKILL.
   */
  private async terminateOwnedChild(managed: ManagedChild): Promise<boolean> {
    if (managed.exited || managed.child.exitCode !== null) {
      managed.exited = true;
      return true;
    }

    return new Promise<boolean>((resolveDone) => {
      let settled = false;
      let sigkillTimer: ReturnType<typeof setTimeout> | null = null;
      let finalTimer: ReturnType<typeof setTimeout> | null = null;

      const finish = (confirmedExited: boolean) => {
        if (settled) return;
        settled = true;
        clearTimeout(gracefulTimer);
        if (sigkillTimer) clearTimeout(sigkillTimer);
        if (finalTimer) clearTimeout(finalTimer);
        resolveDone(confirmedExited);
      };

      void managed.exitPromise.then(() => {
        finish(true);
      });

      this.requestGracefulStdinShutdown(managed);

      const gracefulTimer = setTimeout(() => {
        if (settled || managed.exited) return;
        try {
          managed.child.kill('SIGTERM');
        } catch {
          // Best-effort cleanup of our own spawned child only.
        }
        sigkillTimer = setTimeout(() => {
          if (settled || managed.exited) return;
          try {
            managed.child.kill('SIGKILL');
          } catch {
            // Best-effort cleanup of our own spawned child only.
          }
          finalTimer = setTimeout(() => {
            finish(managed.exited || managed.child.exitCode !== null);
          }, SIGKILL_CONFIRM_MS);
        }, SIGTERM_WAIT_MS);
      }, SHUTDOWN_TIMEOUT_MS);
    });
  }

  private async stopInternal(emitFinalStopped: boolean): Promise<boolean> {
    const owned = this.managed;
    this.active = null;
    if (owned) {
      const confirmedExited = await this.terminateOwnedChild(owned);
      if (!confirmedExited) {
        this.emitStatus({
          state: 'error',
          connectionGen: this.connectionGen,
          instanceId: null,
          mirrorEnabled: this.enableDiaryMirror,
          syncEnabled: false,
          errorCode: 'BACKEND_STOP_FAILED',
          errorDetail: '受管本地后端进程未能确认退出，未切换为 stopped 状态',
        });
        return false;
      }
      if (this.managed === owned) {
        this.managed = null;
      }
    }
    if (emitFinalStopped) {
      this.emitStatus({
        state: 'stopped',
        connectionGen: this.connectionGen,
        instanceId: null,
        mirrorEnabled: this.enableDiaryMirror,
        syncEnabled: false,
        errorCode: null,
        errorDetail: null,
      });
    }
    return true;
  }
}
