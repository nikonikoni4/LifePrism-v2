// @vitest-environment node
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ActiveBackendConnection, BackendProcessManager } from '../../main/backendProcess';
import { LocalApiClient, LocalApiError } from '../../main/localApiClient';

function makeMockBackend(conn: ActiveBackendConnection | null): BackendProcessManager {
  return {
    getActiveConnection: () => (conn ? { ...conn } : null),
  } as unknown as BackendProcessManager;
}

describe('LocalApiClient runtime schema validation & connection isolation (CT-03, P1-04, P1-06)', () => {
  const originalFetch = globalThis.fetch;

  afterEach(() => {
    globalThis.fetch = originalFetch;
  });

  it('CT-03: rejects malformed backend responses (invalid mirror_status, unsafe sync_seq, or mismatched instance_id)', async () => {
    const conn: ActiveBackendConnection = {
      connectionGen: 2,
      instanceId: 'win#a1b2c3d4e5f6',
      localUrl: 'http://127.0.0.1:19001',
      localPort: 19001,
      localApiToken: 'tok-secret',
      mirrorEnabled: true,
      syncEnabled: false,
    };
    const api = new LocalApiClient(makeMockBackend(conn));

    // 1. Invalid mirror_status ('needs_manual_review' instead of canonical 'needs_review') must fail validation!
    globalThis.fetch = vi.fn(async (_url, init) => {
      // Also verify P1-06: redirect='error' is ALWAYS enforced on authenticated local API requests!
      expect(init?.redirect).toBe('error');
      return new Response(
        JSON.stringify({
          date: '2026-12-15',
          content_md: 'hi',
          content_hash: 'abc',
          word_count: 2,
          created_at: '2026-12-15T00:00:00Z',
          updated_at: '2026-12-15T00:00:00Z',
          updated_by: 'win',
          sync_seq: 1,
          instance_id: 'win#a1b2c3d4e5f6',
          mirror_status: 'needs_manual_review',
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      );
    }) as unknown as typeof fetch;

    const badSave = await api.saveDiary({
      date: '2026-12-15',
      contentMd: 'hi',
      expectedState: 'absent',
      expectedSyncSeq: 0,
      expectedInstanceId: 'win#a1b2c3d4e5f6',
      connectionGen: 2,
    });
    expect(badSave.ok).toBe(false);
    if (!badSave.ok) {
      expect(badSave.code).toBe('INVALID_BACKEND_RESPONSE');
    }

    // 2. Snapshot returning wrong instance_id must throw LocalApiError!
    globalThis.fetch = vi.fn(async () =>
      new Response(
        JSON.stringify({
          date: '2026-12-15',
          content_md: 'hi',
          content_hash: 'abc',
          word_count: 2,
          created_at: '2026-12-15T00:00:00Z',
          updated_at: '2026-12-15T00:00:00Z',
          updated_by: 'win',
          sync_seq: 1,
          instance_id: 'win#OTHERINSTANCE',
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      ),
    ) as unknown as typeof fetch;

    await expect(api.getDiarySnapshot('2026-12-15')).rejects.toBeInstanceOf(LocalApiError);
  });

  it('P1-04: rejects query response if active connection changed while request was in flight', async () => {
    let activeConn: ActiveBackendConnection = {
      connectionGen: 1,
      instanceId: 'win#instA',
      localUrl: 'http://127.0.0.1:19001',
      localPort: 19001,
      localApiToken: 'tok-A',
      mirrorEnabled: true,
      syncEnabled: false,
    };
    const backend = {
      getActiveConnection: () => ({ ...activeConn }),
    } as unknown as BackendProcessManager;
    const api = new LocalApiClient(backend);

    globalThis.fetch = vi.fn(async () => {
      // Simulate backend restart/switch during in-flight GET
      activeConn = { ...activeConn, connectionGen: 2, instanceId: 'win#instB' };
      return new Response(
        JSON.stringify({
          date: '2026-12-15',
          content_md: 'from instA',
          content_hash: 'abc',
          word_count: 10,
          created_at: '2026-12-15T00:00:00Z',
          updated_at: '2026-12-15T00:00:00Z',
          updated_by: 'win',
          sync_seq: 1,
          instance_id: 'win#instA',
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      );
    }) as unknown as typeof fetch;

    await expect(api.getDiarySnapshot('2026-12-15')).rejects.toMatchObject({
      code: 'STALE_CONNECTION_GEN',
    });
  });
});
