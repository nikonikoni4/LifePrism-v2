// @vitest-environment node
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import type { ChildProcess } from 'node:child_process';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { BackendStatusDto } from '@bridge/types';

class FakeChildProcess extends EventEmitter {
  stdin = new PassThrough();
  stdout = new PassThrough();
  stderr = new PassThrough();
  pid = 42424;
  exitCode: number | null = null;
  killed = false;
  ignoreKill = false;
  killCalls: Array<NodeJS.Signals | number | undefined> = [];

  kill(signal?: NodeJS.Signals | number): boolean {
    this.killCalls.push(signal);
    if (this.ignoreKill) {
      return false;
    }
    this.killed = true;
    this.exitCode = 0;
    queueMicrotask(() => {
      this.emit('exit', 0, signal ?? null);
    });
    return true;
  }

  emitExit(code: number | null, signal: NodeJS.Signals | null = null): void {
    this.exitCode = code;
    this.emit('exit', code, signal);
  }
}

const spawnQueue: FakeChildProcess[] = [];
const spawnMock = vi.hoisted(() =>
  vi.fn(() => {
    const next = spawnQueue.shift();
    if (!next) {
      throw new Error('No FakeChildProcess queued');
    }
    return next as unknown as ChildProcess;
  }),
);

vi.mock('node:child_process', () => ({
  spawn: spawnMock,
}));

import { BackendProcessManager } from '../../main/backendProcess';

describe('BackendProcessManager lifecycle state machine (P1-07 / LC-04, LC-05, LC-06)', () => {
  const originalFetch = globalThis.fetch;

  beforeEach(() => {
    spawnQueue.length = 0;
    spawnMock.mockClear();
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.useRealTimers();
  });

  it('LC-04: child exiting during HTTP health check MUST NOT transition manager to ready', async () => {
    const child = new FakeChildProcess();
    spawnQueue.push(child);

    let resolveHealth!: (resp: Response) => void;
    globalThis.fetch = vi.fn(
      () =>
        new Promise<Response>((r) => {
          resolveHealth = r;
        }),
    ) as unknown as typeof fetch;

    const statuses: BackendStatusDto[] = [];
    const manager = new BackendProcessManager({
      repoRoot: 'D:/fake-repo',
      dataDir: 'D:/fake-repo/.local/test',
      onStatusChange: (s) => statuses.push(s),
    });

    const startPromise = manager.start();
    // Emit ready handshake JSON line
    child.stdout.write(
      `${JSON.stringify({
        event: 'ready',
        instance_id: 'win#a1b2c3d4e5f6',
        local_url: 'http://127.0.0.1:18888',
        local_port: 18888,
        local_api_token: 'tok-1',
        sync_enabled: false,
      })}\n`,
    );

    // Wait until health fetch has been invoked
    await vi.waitFor(() => {
      expect(globalThis.fetch).toHaveBeenCalledTimes(1);
    });

    // Child crashes while health check is still pending!
    child.emitExit(1);

    // Health check finally returns 200 OK from just before exit
    resolveHealth(
      new Response(
        JSON.stringify({
          status: 'ok',
          instance_id: 'win#a1b2c3d4e5f6',
          current_sync_seq: 0,
          registered_tables: [],
          mirror_enabled: true,
          mirror_pending_count: 0,
          mirror_review_count: 0,
          mirror_errors: {},
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    );

    const finalStatus = await startPromise;
    expect(finalStatus.state).not.toBe('ready');
    expect(manager.getActiveConnection()).toBeNull();
    expect(statuses.some((s) => s.state === 'ready')).toBe(false);
  });

  it('LC-05: child refusing to exit during stop() MUST NOT report stopped', async () => {
    vi.useFakeTimers();
    const child = new FakeChildProcess();
    child.ignoreKill = true;
    spawnQueue.push(child);

    globalThis.fetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          status: 'ok',
          instance_id: 'win#a1b2c3d4e5f6',
          current_sync_seq: 0,
          registered_tables: [],
          mirror_enabled: true,
          mirror_pending_count: 0,
          mirror_review_count: 0,
          mirror_errors: {},
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    ) as unknown as typeof fetch;

    const manager = new BackendProcessManager({
      repoRoot: 'D:/fake-repo',
      dataDir: 'D:/fake-repo/.local/test',
      onStatusChange: () => {},
    });

    const startPromise = manager.start();
    child.stdout.write(
      `${JSON.stringify({
        event: 'ready',
        instance_id: 'win#a1b2c3d4e5f6',
        local_url: 'http://127.0.0.1:18888',
        local_port: 18888,
        local_api_token: 'tok-1',
        sync_enabled: false,
      })}\n`,
    );
    const started = await startPromise;
    expect(started.state).toBe('ready');

    const stopPromise = manager.stop();
    await vi.advanceTimersByTimeAsync(10_000);
    await stopPromise;

    expect(manager.getStatus().state).not.toBe('stopped');
    expect(manager.getStatus().errorCode).toBe('BACKEND_STOP_FAILED');
  });

  it('LC-06: stop() called during in-flight restart() MUST prevent spawning a new backend process', async () => {
    const child1 = new FakeChildProcess();
    child1.ignoreKill = true; // We will emit exit manually after stop() arrives
    const child2 = new FakeChildProcess();
    spawnQueue.push(child1, child2);

    globalThis.fetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          status: 'ok',
          instance_id: 'win#a1b2c3d4e5f6',
          current_sync_seq: 0,
          registered_tables: [],
          mirror_enabled: true,
          mirror_pending_count: 0,
          mirror_review_count: 0,
          mirror_errors: {},
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    ) as unknown as typeof fetch;

    const manager = new BackendProcessManager({
      repoRoot: 'D:/fake-repo',
      dataDir: 'D:/fake-repo/.local/test',
      onStatusChange: () => {},
    });

    const startP = manager.start();
    child1.stdout.write(
      `${JSON.stringify({
        event: 'ready',
        instance_id: 'win#a1b2c3d4e5f6',
        local_url: 'http://127.0.0.1:18888',
        local_port: 18888,
        local_api_token: 'tok-1',
        sync_enabled: false,
      })}\n`,
    );
    await startP;
    expect(spawnMock).toHaveBeenCalledTimes(1);

    // User clicks restart, and before child1 finishes exiting, user initiates app quit (stop)!
    const restartP = manager.restart();
    const stopP = manager.stop();
    child1.emitExit(0);

    await Promise.all([restartP, stopP]);
    expect(spawnMock).toHaveBeenCalledTimes(1);
    expect(manager.getStatus().state).toBe('stopped');
  });
});
