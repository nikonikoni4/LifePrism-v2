import { describe, expect, it } from 'vitest';
import type { Results } from '@bridge/settings';
import { findRecentlyVerifiedPeer, probeLanSyncHost } from '../../main/syncProbe';

const baseHost: Results['host'] = {
  host_instance_id: 'win#123456789012',
  protocol_version: 2,
  enabled: true,
  port: 64306,
  tls_fingerprint: 'a'.repeat(64),
  mdns_service_type: '_lifeprism-sync._tcp.local.',
  mdns_service_name: 'win-host._lifeprism-sync._tcp.local.',
  lan_addresses: ['192.168.1.20'],
  error_code: null,
  error_detail: null,
};

function makePeer(overrides: Partial<Results['peers'][number]> = {}): Results['peers'][number] {
  return {
    peer_id: 'peer-1',
    peer_instance_id: 'ios#123456789012',
    display_name: 'My iPhone',
    created_at: '2026-12-25T09:00:00.000000Z',
    last_seen_at: null,
    last_hello_at: null,
    last_sync_at: null,
    last_activity_at: null,
    last_remote_ip: null,
    is_online: false,
    revoked_at: null,
    is_revoked: false,
    ...overrides,
  };
}

describe('syncProbe two-tier peer reachability', () => {
  it('returns host_failed when sync host is disabled or has no LAN addresses', async () => {
    const disabled = await probeLanSyncHost({ ...baseHost, enabled: false }, []);
    expect(disabled.ok).toBe(false);
    expect(disabled.stage).toBe('host_failed');

    const noLan = await probeLanSyncHost({ ...baseHost, lan_addresses: [] }, []);
    expect(noLan.ok).toBe(false);
    expect(noLan.stage).toBe('host_failed');
  });

  it('recognizes only recent non-revoked authenticated peer handshakes within 15s window', () => {
    const now = Date.parse('2026-12-25T10:00:30.000Z');

    // Stale handshake (30s ago) must NOT count as live peer reachability.
    expect(
      findRecentlyVerifiedPeer(
        [makePeer({ last_activity_at: '2026-12-25T10:00:00.000000Z', last_remote_ip: '192.168.1.55' })],
        now,
      ),
    ).toBeNull();

    // Revoked peer must be ignored even if timestamp is fresh.
    expect(
      findRecentlyVerifiedPeer(
        [makePeer({ is_revoked: true, last_activity_at: '2026-12-25T10:00:25.000000Z' })],
        now,
      ),
    ).toBeNull();

    // Fresh handshake (5s ago) returns verified peer details.
    const fresh = findRecentlyVerifiedPeer(
      [
        makePeer({
          display_name: 'iPhone 16 Pro',
          last_hello_at: '2026-12-25T10:00:25.000000Z',
          last_activity_at: '2026-12-25T10:00:25.000000Z',
          last_remote_ip: '192.168.1.88',
        }),
      ],
      now,
    );
    expect(fresh).toEqual({
      name: 'iPhone 16 Pro',
      ip: '192.168.1.88',
      at: '2026-12-25T10:00:25.000000Z',
    });

    // Online long-poll peer counts as live verified even before timestamp updates.
    const online = findRecentlyVerifiedPeer(
      [
        makePeer({
          display_name: 'iPhone Online',
          is_online: true,
          last_remote_ip: '192.168.1.99',
        }),
      ],
      now,
    );
    expect(online?.name).toBe('iPhone Online');
    expect(online?.ip).toBe('192.168.1.99');
  });
});
