import { createHash, timingSafeEqual } from 'node:crypto';
import { request as httpsRequest } from 'node:https';
import type { TLSSocket } from 'node:tls';
import type { Results, SyncProbeResult } from '@bridge/settings';

const RECENT_HANDSHAKE_WINDOW_MS = 15_000;

function constantTimeHexEqual(a: string, b: string): boolean {
  const left = Buffer.from(a.trim().toLowerCase(), 'utf8');
  const right = Buffer.from(b.trim().toLowerCase(), 'utf8');
  if (left.length !== right.length) return false;
  return timingSafeEqual(left, right);
}

export function findRecentlyVerifiedPeer(
  peers: Results['peers'],
  nowMs: number,
): { name: string; ip: string | null; at: string } | null {
  for (const peer of peers) {
    if (peer.is_revoked) continue;
    if (peer.is_online) {
      return {
        name: peer.display_name,
        ip: peer.last_remote_ip ?? null,
        at: peer.last_activity_at ?? peer.last_hello_at ?? new Date(nowMs).toISOString(),
      };
    }
  }
  let freshest: { name: string; ip: string | null; at: string; tsMs: number } | null = null;
  for (const peer of peers) {
    if (peer.is_revoked) continue;
    const rawTs = peer.last_activity_at ?? peer.last_hello_at ?? peer.last_sync_at ?? null;
    if (!rawTs) continue;
    const tsMs = Date.parse(rawTs);
    if (!Number.isFinite(tsMs)) continue;
    if (nowMs - tsMs > RECENT_HANDSHAKE_WINDOW_MS) continue;
    if (!freshest || tsMs > freshest.tsMs) {
      freshest = {
        name: peer.display_name,
        ip: peer.last_remote_ip ?? null,
        at: rawTs,
        tsMs,
      };
    }
  }
  return freshest ? { name: freshest.name, ip: freshest.ip, at: freshest.at } : null;
}

/**
 * Two-tier LAN Sync Host probe:
 * 1. Verifies local HTTPS/TLS listener, leaf DER SHA-256 pin, and `/sync/v1/hello` auth gate.
 * 2. Checks whether any active paired phone recently completed a real authenticated handshake;
 *    never reports a local self-loopback HTTP 401 as "phone connected".
 */
export async function probeLanSyncHost(
  host: Results['host'],
  peers: Results['peers'],
  preferredAddress?: string,
  timeoutMs = 5000,
): Promise<SyncProbeResult> {
  const activePeers = peers.filter((p) => !p.is_revoked);
  const peerCount = activePeers.length;
  const mdnsActive = Boolean(host.mdns_service_name);
  const checkedAt = new Date().toISOString();

  if (!host.enabled || !host.port || !host.tls_fingerprint) {
    return {
      ok: false,
      stage: 'host_failed',
      latencyMs: 0,
      url: null,
      port: host.port ?? null,
      fingerprintMatched: false,
      mdnsActive: false,
      peerCount,
      verifiedPeerName: null,
      verifiedPeerIp: null,
      verifiedAt: null,
      checkedAt,
      message: host.error_detail || '同步服务未开启，请先开启局域网同步开关。',
    };
  }

  const chosen =
    (preferredAddress && host.lan_addresses.includes(preferredAddress)
      ? preferredAddress
      : host.lan_addresses[0]) || '';

  if (!chosen) {
    return {
      ok: false,
      stage: 'host_failed',
      latencyMs: 0,
      url: null,
      port: host.port,
      fingerprintMatched: false,
      mdnsActive,
      peerCount,
      verifiedPeerName: null,
      verifiedPeerIp: null,
      verifiedAt: null,
      checkedAt,
      message: '未检测到可用局域网 IP 地址，请检查 Wi-Fi 或以太网连接。',
    };
  }

  const authority = chosen.includes(':') && !chosen.startsWith('[') ? `[${chosen}]` : chosen;
  const url = `https://${authority}:${host.port}`;
  const expectedFp = host.tls_fingerprint.toLowerCase();
  const startedAt = Date.now();

  return new Promise<SyncProbeResult>((resolve) => {
    let settled = false;
    let observedFingerprint: string | null = null;
    const finish = (result: SyncProbeResult) => {
      if (settled) return;
      settled = true;
      resolve(result);
    };

    const req = httpsRequest(
      {
        host: chosen,
        port: host.port!,
        path: '/sync/v1/hello',
        method: 'GET',
        // Self-signed LAN certificate; authenticity is verified strictly via leaf DER SHA-256 pinning below.
        rejectUnauthorized: false,
        timeout: timeoutMs,
      },
      (res) => {
        const tlsSocket = res.socket as TLSSocket;
        const peerCert =
          typeof tlsSocket.getPeerCertificate === 'function'
            ? tlsSocket.getPeerCertificate(false)
            : null;
        if (peerCert && Buffer.isBuffer(peerCert.raw) && peerCert.raw.length > 0) {
          observedFingerprint = createHash('sha256').update(peerCert.raw).digest('hex');
        }
        res.resume();

        const nowMs = Date.now();
        const nowIso = new Date(nowMs).toISOString();
        const latencyMs = Math.max(1, nowMs - startedAt);
        const fingerprintMatched =
          observedFingerprint !== null && constantTimeHexEqual(observedFingerprint, expectedFp);
        const status = res.statusCode ?? 0;

        if (!fingerprintMatched) {
          finish({
            ok: false,
            stage: 'host_failed',
            latencyMs,
            url,
            port: host.port,
            fingerprintMatched: false,
            mdnsActive,
            peerCount,
            verifiedPeerName: null,
            verifiedPeerIp: null,
            verifiedAt: null,
            checkedAt: nowIso,
            message: '端口返回的 TLS 证书指纹与当前服务不一致，请重启本地服务后重试。',
          });
          return;
        }

        // `/sync/v1/hello` requires Bearer auth, so 401 proves only that the local HTTPS listener is up.
        if (status === 401 || (status >= 200 && status < 300)) {
          const mdnsLabel = mdnsActive ? 'mDNS 已广播' : 'mDNS 未广播';
          if (peerCount === 0) {
            finish({
              ok: true,
              stage: 'host_ready_no_peers',
              latencyMs,
              url,
              port: host.port,
              fingerprintMatched: true,
              mdnsActive,
              peerCount: 0,
              verifiedPeerName: null,
              verifiedPeerIp: null,
              verifiedAt: null,
              checkedAt: nowIso,
              message: `本机服务已监听 ${chosen}:${host.port}（${mdnsLabel}），等待手机扫码配对。`,
            });
            return;
          }

          const recentPeer = findRecentlyVerifiedPeer(activePeers, nowMs);
          if (recentPeer) {
            const ipNote = recentPeer.ip ? `（${recentPeer.ip}）` : '';
            finish({
              ok: true,
              stage: 'peer_verified',
              latencyMs,
              url,
              port: host.port,
              fingerprintMatched: true,
              mdnsActive,
              peerCount,
              verifiedPeerName: recentPeer.name,
              verifiedPeerIp: recentPeer.ip,
              verifiedAt: recentPeer.at,
              checkedAt: nowIso,
              message: `已收到 ${recentPeer.name}${ipNote} 的实测握手，端到端连通正常。`,
            });
            return;
          }

          finish({
            ok: true,
            stage: 'host_ready_awaiting_peer',
            latencyMs,
            url,
            port: host.port,
            fingerprintMatched: true,
            mdnsActive,
            peerCount,
            verifiedPeerName: null,
            verifiedPeerIp: null,
            verifiedAt: null,
            checkedAt: nowIso,
            message: `本机服务已监听 ${chosen}:${host.port}（${mdnsLabel}），但尚未收到手机实测握手。`,
          });
          return;
        }

        finish({
          ok: false,
          stage: 'host_failed',
          latencyMs,
          url,
          port: host.port,
          fingerprintMatched,
          mdnsActive,
          peerCount,
          verifiedPeerName: null,
          verifiedPeerIp: null,
          verifiedAt: null,
          checkedAt: nowIso,
          message: `同步端口返回了意外状态码 HTTP ${status}，请检查本地后端诊断日志。`,
        });
      },
    );

    req.on('timeout', () => {
      req.destroy(new Error('ETIMEDOUT'));
    });

    req.on('error', (err) => {
      const latencyMs = Math.max(1, Date.now() - startedAt);
      const code = (err as NodeJS.ErrnoException).code ?? err.message;
      finish({
        ok: false,
        stage: 'host_failed',
        latencyMs,
        url,
        port: host.port,
        fingerprintMatched: false,
        mdnsActive,
        peerCount,
        verifiedPeerName: null,
        verifiedPeerIp: null,
        verifiedAt: null,
        checkedAt: new Date().toISOString(),
        message: `无法访问 ${url}（${code}），请检查本机防火墙或局域网网卡设置。`,
      });
    });

    req.end();
  });
}
