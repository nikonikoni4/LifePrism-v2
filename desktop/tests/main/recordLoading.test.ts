// @vitest-environment node
import { afterEach, expect, it, vi } from 'vitest';
import { IPC_CHANNELS } from '@bridge/channels';
import { recordLoadSchema } from '@bridge/schemas';
import type { DesktopBridgeApi } from '@bridge/types';
import type { BackendProcessManager } from '../../main/backendProcess';
import { LocalApiClient } from '../../main/localApiClient';

const { expose, invoke } = vi.hoisted(() => ({
  expose: vi.fn<(key: string, api: DesktopBridgeApi) => void>(),
  invoke: vi.fn(),
}));
vi.mock('electron', () => ({
  contextBridge: { exposeInMainWorld: expose }, ipcRenderer: { invoke },
}));

afterEach(() => vi.unstubAllGlobals());

it('forwards record ranges and IDs via preload and IPC validation', async () => {
  await import('../../preload/index');
  const bridge = expose.mock.calls[0]![1];
  for (const options of [
    { startTime: '2026-12-20T00:00:00.000Z', endTime: '2026-12-26T23:59:59.999999Z' },
    { entryId: 'older-entry' },
  ]) {
    await bridge.records.load(options);
    expect(invoke).toHaveBeenLastCalledWith(IPC_CHANNELS.RECORDS_LOAD, options);
    expect(recordLoadSchema.parse(options)).toEqual(options);
  }
  expect(recordLoadSchema.safeParse({ entryId: '../types' }).success).toBe(false);
});

function recordsClient() {
  const backend = { getActiveConnection: () => ({
    connectionGen: 1, instanceId: 'win#test', localUrl: 'http://127.0.0.1:19001',
    localPort: 19001, localApiToken: 'fixture', mirrorEnabled: false, syncEnabled: true,
  }) };
  return new LocalApiClient(backend as unknown as BackendProcessManager);
}

it('loads an exact record and only fetches deleted types for missing parents', async () => {
  const calls: string[] = [];
  const entry = { id: 'older-entry', type_id: 'retired', source_kind: 'manual' };
  const retired = { id: 'retired', source_kind: 'manual', name: '阅读' };
  vi.stubGlobal('fetch', async (raw: string) => {
    const url = new URL(raw);
    const path = url.pathname.split('/custom-records')[1] + url.search;
    calls.push(path);
    if (path === '/types') return Response.json([]);
    if (path === '/types?deleted_only=true') return Response.json([retired]);
    if (path === '/entries/older-entry') return Response.json(entry);
    if (path === '/entries/gone') return Response.json({}, { status: 404 });
    throw new Error('unexpected list fetch');
  });
  const api = recordsClient();
  const result = await api.loadRecords({ entryId: entry.id });
  expect(result).toMatchObject({ types: [], deletedTypes: [retired], entries: [entry] });
  expect(calls).toEqual(['/types', '/entries/older-entry', '/types?deleted_only=true']);
  calls.length = 0;
  expect((await api.loadRecords({ entryId: 'gone' })).entries).toEqual([]);
  expect(calls).toEqual(['/types', '/entries/gone']);
});

it('probes through the last microsecond before a loaded window', async () => {
  const pages: URLSearchParams[] = [];
  vi.stubGlobal('fetch', async (raw: string) => {
    const url = new URL(raw);
    if (url.pathname.endsWith('/entries')) pages.push(url.searchParams);
    return Response.json([]);
  });
  const startTime = '2026-12-21T00:00:00.000Z';
  const endTime = '2026-12-27T23:59:59.999999Z';
  await recordsClient().loadRecords({ startTime, endTime });
  expect(pages[0]?.get('start_time')).toBe(startTime);
  expect(pages[0]?.get('end_time')).toBe(endTime);
  expect(pages[1]?.get('end_time')).toBe('2026-12-20T23:59:59.999999Z');
});
