// @vitest-environment node
import { afterEach, describe, expect, it, vi } from 'vitest';
import { settingsCommand } from '@bridge/settings';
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

  it('never sends an unfiltered HTTP request for an empty media selection', async () => {
    const api = new LocalApiClient(makeMockBackend({
      connectionGen: 1, instanceId: 'win#test', localUrl: 'http://127.0.0.1:19001',
      localPort: 19001, localApiToken: 'fixture', mirrorEnabled: false, syncEnabled: true,
    }));
    globalThis.fetch = vi.fn(async () => Response.json([]));
    expect(await api.listMedia({ ownerType: 'custom_record', ownerIds: [] })).toEqual([]);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it('only exposes grant status to the desktop and never accepts a key or a recipient URL', async () => {
    const api = new LocalApiClient(makeMockBackend({
      connectionGen: 1, instanceId: 'win#test', localUrl: 'http://127.0.0.1:19001',
      localPort: 19001, localApiToken: 'fixture', mirrorEnabled: false, syncEnabled: true,
    }));
    const data = {
      instance_id: 'win#test', revision: 1, peer_id: 'phone', provider_ids: ['provider'],
      include_keys: true,
    };
    const kind = 'authorizeProviders';
    expect(settingsCommand.safeParse({ kind, data }).success).toBe(true);
    for (const extra of [
      { include_keys: undefined }, { provider_ids: [] }, { provider_ids: ['p', 'p'] },
      { peer_id: '../other' }, { key: 'forbidden' }, { base_url: 'https://example.org' },
    ]) {
      expect(settingsCommand.safeParse({ kind, data: { ...data, ...extra } }).success).toBe(false);
    }
    const status = { state: 'pending', grant_id: 'grant', remaining_seconds: 120 };
    const calls: string[] = [];
    globalThis.fetch = vi.fn(async (url: string, init?: RequestInit) => {
      calls.push(init?.method + ' ' + new URL(url).pathname);
      return Response.json(calls.length > 3 ? { ...status, keys: { p: 'forbidden' } } : status);
    }) as unknown as typeof fetch;
    await expect(api.settings({ kind, data })).resolves.toEqual(status);
    await api.settings({ kind: 'transferStatus', peer: 'phone' });
    await api.settings({ kind: 'revokeTransfer', data: { peer_id: 'phone', grant_id: 'grant' } });
    expect(calls).toEqual([
      'POST /api/v1/sync/provider-transfers', 'GET /api/v1/sync/provider-transfers/phone',
      'POST /api/v1/sync/provider-transfers/revoke',
    ]);
    await expect(api.settings({ kind: 'transferStatus', peer: 'phone' })).rejects.toThrow('授权状态无效');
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

  it('uploads in-memory media buffer with octet-stream headers and connection guards', async () => {
    const conn: ActiveBackendConnection = {
      connectionGen: 4,
      instanceId: 'win#a1b2c3d4e5f6',
      localUrl: 'http://127.0.0.1:19001',
      localPort: 19001,
      localApiToken: 'tok-media',
      mirrorEnabled: true,
      syncEnabled: false,
    };
    const api = new LocalApiClient(makeMockBackend(conn));
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

    globalThis.fetch = vi.fn(async (url, init) => {
      expect(String(url)).toContain('/api/v1/media?');
      expect(String(url)).toContain('owner_type=diary');
      expect(String(url)).toContain('owner_id=2026-12-19');
      expect(String(url)).toContain('ext=png');
      expect(init?.method).toBe('POST');
      expect(init?.redirect).toBe('error');
      const headers = init?.headers as Record<string, string>;
      expect(headers['X-LifePrism-Token']).toBe('tok-media');
      expect(headers['Content-Type']).toBe('application/octet-stream');
      expect(headers['Content-Length']).toBe(String(pngBytes.byteLength));
      return new Response(
        JSON.stringify({
          id: 'att_123',
          owner_type: 'diary',
          owner_id: '2026-12-19',
          sha256: 'a'.repeat(64),
          media_kind: 'image',
          ext: 'png',
          mime_type: 'image/png',
          size_bytes: pngBytes.byteLength,
          sort_order: 2,
          transcript_text: null,
          created_at: '2026-12-19T13:00:00.000000Z',
          updated_at: '2026-12-19T13:00:00.000000Z',
          updated_by: 'win#a1b2c3d4e5f6',
          deleted_at: null,
          sync_seq: 1,
        }),
        { status: 201, headers: { 'Content-Type': 'application/json' } },
      );
    }) as unknown as typeof fetch;

    const uploaded = await api.uploadMediaBuffer({
      bytes: pngBytes,
      ownerType: 'diary',
      ownerId: '2026-12-19',
      mediaKind: 'image',
      ext: 'png',
      mimeType: 'image/png',
      sortOrder: 2,
      connectionGen: 4,
      expectedInstanceId: 'win#a1b2c3d4e5f6',
      attachmentId: 'att_123',
    });

    expect(uploaded.item.id).toBe('att_123');
    expect(uploaded.connectionGen).toBe(4);
    expect(uploaded.instanceId).toBe('win#a1b2c3d4e5f6');

    await expect(
      api.uploadMediaBuffer({
        bytes: pngBytes,
        ownerType: 'diary',
        ownerId: '2026-12-19',
        mediaKind: 'image',
        ext: 'png',
        mimeType: 'image/png',
        sortOrder: 3,
        connectionGen: 3,
        expectedInstanceId: 'win#a1b2c3d4e5f6',
      }),
    ).rejects.toMatchObject({ code: 'STALE_CONNECTION_GEN' });
  });
});
