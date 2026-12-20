import { createHash, timingSafeEqual } from 'node:crypto';
import { request as httpsRequest } from 'node:https';
import type { TLSSocket } from 'node:tls';
import type { Results, SyncProbeResult } from '@bridge/settings';

function constantTimeHexEqual(a: string, b: string): boolean {
  const left = Buffer.from(a.trim().toLowerCase(), 'utf8');
  const right = Buffer.from(b.trim().toLowerCase(), 'utf8');
  if (left.length !== right.length) return false;
  return timingSafeEqual(left, right);
}

/**
 * Perform a real local HTTPS/TLS probe against the running Windows LAN Sync Host.
 * Verifies TCP/HTTPS reachability on the chosen LAN IP + port, leaf DER SHA-256 pin match,
 * and expected HTTP response from `/sync/v1/hello`.
 */
export async function probeLanSyncHost(
  host: Results['host'],
  peers: Results['peers'],
  preferredAddress?: string,
  timeoutMs = 5000,
): Promise<SyncProbeResult> {
  const peerCount = peers.length;
  const mdnsActive = Boolean(host.mdns_service_name);

  if (!host.enabled || !host.port || !host.tls_fingerprint) {
    return {
      ok: false,
      latencyMs: 0,
      url: null,
      fingerprintMatched: false,
      mdnsActive: false,
      peerCount,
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
      latencyMs: 0,
      url: null,
      fingerprintMatched: false,
      mdnsActive,
      peerCount,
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
        port: host.port,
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
        // Drain response body so the socket closes cleanly.
        res.resume();

        const latencyMs = Math.max(1, Date.now() - startedAt);
        const fingerprintMatched =
          observedFingerprint !== null && constantTimeHexEqual(observedFingerprint, expectedFp);
        const status = res.statusCode ?? 0;

        if (!fingerprintMatched) {
          finish({
            ok: false,
            latencyMs,
            url,
            fingerprintMatched: false,
            mdnsActive,
            peerCount,
            message: '端口返回的 TLS 证书指纹与当前服务不一致，请重启本地服务后重试。',
          });
          return;
        }

        // `/sync/v1/hello` requires Bearer auth, so 401 proves the sync host HTTPS stack is alive & enforcing auth.
        if (status === 401 || (status >= 200 && status < 300)) {
          const extras: string[] = ['TLS 指纹正常'];
          extras.push(mdnsActive ? '局域网发现已广播' : 'mDNS 未广播');
          extras.push(peerCount > 0 ? `已配对 ${peerCount} 台设备` : '等待手机扫码配对');
          finish({
            ok: true,
            latencyMs,
            url,
            fingerprintMatched: true,
            mdnsActive,
            peerCount,
            message: `同步服务正常（${latencyMs} ms · ${extras.join(' · ')}）`,
          });
          return;
        }

        finish({
          ok: false,
          latencyMs,
          url,
          fingerprintMatched,
          mdnsActive,
          peerCount,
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
        latencyMs,
        url,
        fingerprintMatched: false,
        mdnsActive,
        peerCount,
        message: `无法访问 ${url}（${code}），请检查本机防火墙或局域网网卡设置。`,
      });
    });

    req.end();
  });
}
