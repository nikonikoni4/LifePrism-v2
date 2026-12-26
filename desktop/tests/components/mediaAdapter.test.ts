import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { mediaOwnerSchema } from '@bridge/schemas';
import type { DesktopBridgeApi } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { mediaAdapter } from '@renderer/platform/mediaAdapter';

describe('media owner filtering across IPC', () => {
  const store = useBackendStatusStore.getState();
  const ready = { ...store.status, state: 'ready' as const, connectionGen: 2, instanceId: 'win#local' };
  const list = vi.fn(async (params: unknown) => {
    const { ownerIds } = mediaOwnerSchema.parse(params);
    return (ownerIds ?? ['all']).map((owner_id) => ({ owner_id }));
  });

  beforeEach(() => {
    list.mockClear();
    store.setStatus(ready);
    window.lifeprism = { media: { list } } as unknown as DesktopBridgeApi;
  });
  afterEach(() => {
    delete window.lifeprism;
    store.setStatus(store.status);
  });

  const ownerType = 'custom_record';
  it('does not turn an empty selection into an unfiltered query', async () => {
    expect(await mediaAdapter.list({ ownerType, ownerIds: [] })).toEqual([]);
    expect(list).not.toHaveBeenCalled();
    expect(await mediaAdapter.list({ ownerType })).toEqual([{ owner_id: 'all' }]);
  });

  it.each([500, 501])('retrieves all %i owners once and validates every batch', async (n) => {
    const ids = Array.from({ length: n }, (_, i) => String(i));
    const rows = await mediaAdapter.list({ ownerType, ownerIds: [...ids, '0'], includeDeleted: true });
    expect(rows.map((row) => row.owner_id)).toEqual(ids);
    for (const [params] of list.mock.calls) {
      expect(params).toMatchObject({ ownerType, includeDeleted: true });
    }
  });

  it.each([{ connectionGen: 3 }, { instanceId: 'win#other' }])('rejects a changed connection %o', async (change) => {
    list.mockImplementationOnce(async () => {
      store.setStatus({ ...ready, ...change });
      return [{ owner_id: '0' }];
    });
    const ownerIds = Array.from({ length: 501 }, (_, i) => String(i));
    await expect(mediaAdapter.list({ ownerType, ownerIds })).rejects.toThrow('连接已变化');
    expect(list).toHaveBeenCalledTimes(1);
  });
});
