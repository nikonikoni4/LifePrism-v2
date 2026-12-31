import { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import type { Results, SyncProbeResult, SyncRequestStatus } from '@bridge/settings';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { message, useSettings } from './parts';

const PEER_VERIFY_WAIT_SECONDS = 15;
const PEER_VERIFY_POLL_MS = 1200;
const SYNC_REQUEST_POLL_MS = 1000;
const LATE_RECEIPT_POLL_MS = 10_000;

export function findFreshHandshakePeer(
  list: Results['peers'],
  sinceMs: number,
): { name: string; ip: string | null; at: string } | null {
  for (const peer of list) {
    if (peer.is_revoked) continue;
    if (peer.is_online) {
      return {
        name: peer.display_name,
        ip: peer.last_remote_ip ?? null,
        at: peer.last_activity_at ?? peer.last_hello_at ?? new Date().toISOString(),
      };
    }
    const rawTs = peer.last_activity_at ?? peer.last_hello_at ?? peer.last_sync_at ?? null;
    if (!rawTs) continue;
    const tsMs = Date.parse(rawTs);
    if (Number.isFinite(tsMs) && tsMs >= sinceMs - 2000) {
      return {
        name: peer.display_name,
        ip: peer.last_remote_ip ?? null,
        at: rawTs,
      };
    }
  }
  return null;
}

type SyncNotice = {
  tone: 'ok' | 'warn' | 'idle' | 'busy' | 'error';
  label: string;
  detail: string;
  action?: '取消请求' | '停止等待';
};

function describeRequest(status: SyncRequestStatus): SyncNotice {
  switch (status.state) {
    case 'pending':
      return {
        tone: 'busy',
        label: `正在等待手机响应同步（剩余 ${status.remaining_seconds} 秒）`,
        detail: '打开 iPhone 上的 LifePrism，连接后将自动同步。',
        action: '取消请求',
      };
    case 'syncing':
      return {
        tone: 'busy',
        label: `正在与 ${status.peer_name ?? '手机'} 同步…`,
        detail: '请保持手机应用在前台。停止等待后，手机可能仍在同步。',
        action: '停止等待',
      };
    case 'cancelled':
      return status.peer_id
        ? { tone: 'idle', label: '已停止等待', detail: '手机可能仍在同步，请在手机上查看进度。' }
        : { tone: 'idle', label: '已取消同步请求', detail: '手机尚未接收此次请求。' };
    case 'expired':
      return status.peer_id
        ? { tone: 'warn', label: '等待同步结果超时', detail: '手机可能仍在同步，收到结果后将自动更新。' }
        : {
            tone: 'warn',
            label: '未收到手机同步响应',
            detail: '请确认手机已打开应用且与电脑连接同一 Wi-Fi。',
          };
    case 'failed':
      return { tone: 'error', label: '同步未完成', detail: status.error_detail || '请检查手机网络后重试。' };
    case 'completed': {
      // A legacy push proves activity only. Even explicit convergence covers rows, not files.
      const s = status.summary;
      if (!s || typeof s.converged !== 'boolean') {
        return { tone: 'warn', label: '检测到同步活动', detail: '缺少手机回执，结果待确认。' };
      }
      const blobs = s.blobs_downloaded + s.blobs_uploaded;
      const counts = `拉取 ${s.pulled_rows} · 推送 ${s.pushed_rows}${blobs > 0 ? ` · 附件 ${blobs}` : ''}`;
      return s.converged
        ? { tone: 'ok', label: '记录已同步', detail: `${counts}。附件状态请在手机确认。` }
        : { tone: 'warn', label: '同步尚未收敛', detail: `已保存部分进度，请再次同步。${counts}` };
    }
  }
}

export function latestPeerSyncAt(
  peers: Results['peers'] | undefined,
  history: Results['history'] | undefined,
): string | null {
  let latestMs = -1;
  let latestIso: string | null = null;
  for (const peer of peers ?? []) {
    if (peer.is_revoked || !peer.last_sync_at) continue;
    const ms = Date.parse(peer.last_sync_at);
    if (Number.isFinite(ms) && ms > latestMs) {
      latestMs = ms;
      latestIso = peer.last_sync_at;
    }
  }
  for (const ev of history?.events ?? []) {
    if (ev.channel === 's3' || ev.status < 200 || ev.status >= 300) continue;
    const ms = Date.parse(ev.at);
    if (Number.isFinite(ms) && ms > latestMs) {
      latestMs = ms;
      latestIso = ev.at;
    }
  }
  return latestIso;
}

export function useSyncControl(preferredAddress?: string) {
  const queryClient = useQueryClient();
  const backendStatus = useBackendStatusStore((s) => s.status);
  const ready = backendStatus.state === 'ready';

  const storage = useQuery({
    queryKey: ['settings', 's3', backendStatus.connectionGen],
    queryFn: () => requestSettings({ kind: 's3', action: 'status', data: {} }),
    enabled: ready,
    retry: false,
    refetchInterval: (q) => (q.state.data?.pending_transfers?.length ? 2000 : 15000),
  });
  const host = useSettings('host');
  const peers = useSettings('peers', 5000);
  const history = useSettings('history', 12000);

  const syncReqQuery = useQuery<SyncRequestStatus | null>({
    queryKey: ['settings', 'syncRequestStatus', backendStatus.connectionGen],
    queryFn: () => requestSettings({ kind: 'syncRequestStatus' }),
    enabled: ready,
    retry: false,
    refetchOnWindowFocus: true,
    refetchInterval: (query) => {
      const status = query.state.data;
      if (status?.state === 'pending' || status?.state === 'syncing') return SYNC_REQUEST_POLL_MS;
      // An accepted request can still receive its phone's completion after timing out.
      return status?.state === 'expired' && status.peer_id ? LATE_RECEIPT_POLL_MS : false;
    },
  });

  const [problem, setProblem] = useState('');
  const [requestingSync, setRequestingSync] = useState(false);
  const [testing, setTesting] = useState(false);
  const [probe, setProbe] = useState<SyncProbeResult | null>(null);
  const [waitState, setWaitState] = useState<{ startedAtMs: number; secondsLeft: number } | null>(null);
  const [peerTimedOut, setPeerTimedOut] = useState(false);
  const waitRunIdRef = useRef(0);
  const handledCompleteIdRef = useRef<string | null>(null);

  const hostData = host.data;
  const addresses = hostData?.lan_addresses ?? [];
  const chosenAddress =
    (preferredAddress && addresses.includes(preferredAddress) ? preferredAddress : addresses[0]) || '';

  const activePeers = (peers.data ?? []).filter((p) => !p.is_revoked);
  const onlinePeers = activePeers.filter((p) => p.is_online);
  const hasPairedPeers = activePeers.length > 0;
  const syncRequest = syncReqQuery.data ?? null;
  const notice = syncRequest && describeRequest(syncRequest);
  const isSyncInFlight =
    requestingSync || syncRequest?.state === 'pending' || syncRequest?.state === 'syncing';
  const lastSyncAt = latestPeerSyncAt(peers.data, history.data);

  // Business data subscriptions live at application scope.
  useEffect(() => {
    if (!syncRequest || syncRequest.state !== 'completed') return;
    if (handledCompleteIdRef.current === syncRequest.request_id) return;
    handledCompleteIdRef.current = syncRequest.request_id;
    for (const kind of ['peers', 'history', 'host']) {
      void queryClient.invalidateQueries({ queryKey: ['settings', kind, backendStatus.connectionGen] });
    }
  }, [queryClient, syncRequest, backendStatus.connectionGen]);

  // 15s peer handshake wait loop after local host self-check passes.
  useEffect(() => {
    if (!waitState) return;
    const runId = waitRunIdRef.current;
    let active = true;

    const countdown = setInterval(() => {
      if (!active || waitRunIdRef.current !== runId) return;
      const elapsedSec = Math.floor((Date.now() - waitState.startedAtMs) / 1000);
      const remaining = Math.max(0, PEER_VERIFY_WAIT_SECONDS - elapsedSec);
      if (remaining <= 0) {
        setWaitState(null);
        setPeerTimedOut(true);
      } else {
        setWaitState((prev) => (prev ? { ...prev, secondsLeft: remaining } : null));
      }
    }, 500);

    const poll = setInterval(() => {
      if (!active || waitRunIdRef.current !== runId) return;
      void requestSettings({ kind: 'peers' })
        .then((latestPeers) => {
          if (!active || waitRunIdRef.current !== runId) return;
          const hit = findFreshHandshakePeer(latestPeers, waitState.startedAtMs);
          if (hit) {
            const ipNote = hit.ip ? `（${hit.ip}）` : '';
            setWaitState(null);
            setPeerTimedOut(false);
            setProbe((prev) =>
              prev
                ? {
                    ...prev,
                    ok: true,
                    stage: 'peer_verified',
                    verifiedPeerName: hit.name,
                    verifiedPeerIp: hit.ip,
                    verifiedAt: hit.at,
                    message: `已收到 ${hit.name}${ipNote} 的实测握手，端到端连通正常。`,
                  }
                : prev,
            );
            void peers.refetch();
          }
        })
        .catch(() => {});
    }, PEER_VERIFY_POLL_MS);

    return () => {
      active = false;
      clearInterval(countdown);
      clearInterval(poll);
    };
  }, [waitState?.startedAtMs]);

  function stopPeerWait() {
    waitRunIdRef.current += 1;
    setWaitState(null);
  }

  function resetProbeState() {
    stopPeerWait();
    setPeerTimedOut(false);
    setProbe(null);
  }

  async function handleTestSync(addressOverride?: string) {
    stopPeerWait();
    setPeerTimedOut(false);
    setProblem('');
    setTesting(true);
    try {
      const startedAtMs = Date.now();
      const targetAddress = addressOverride || chosenAddress || undefined;
      const res = await requestSettings({
        kind: 'probeSync',
        address: targetAddress,
      });
      setProbe(res);
      if (res.stage === 'host_ready_awaiting_peer') {
        waitRunIdRef.current += 1;
        setWaitState({ startedAtMs, secondsLeft: PEER_VERIFY_WAIT_SECONDS });
      }
      await Promise.all([host.refetch(), peers.refetch()]);
    } catch (e) {
      setProblem(message(e));
    } finally {
      setTesting(false);
    }
  }

  async function handleRequestSync() {
    resetProbeState();
    setProblem('');
    setRequestingSync(true);
    try {
      const created = await requestSettings({ kind: 'requestSync' });
      queryClient.setQueryData(['settings', 'syncRequestStatus', backendStatus.connectionGen], created);
      await Promise.all([syncReqQuery.refetch(), peers.refetch()]);
    } catch (e) {
      setProblem(message(e));
    } finally {
      setRequestingSync(false);
    }
  }

  async function handleCancelSync() {
    setProblem('');
    try {
      const cancelled = await requestSettings({ kind: 'cancelSyncRequest' });
      queryClient.setQueryData(['settings', 'syncRequestStatus', backendStatus.connectionGen], cancelled);
      await syncReqQuery.refetch();
    } catch (e) {
      setProblem(message(e));
    }
  }

  return {
    ready,
    storage,
    host,
    peers,
    history,
    syncReqQuery,
    hostData,
    addresses,
    chosenAddress,
    activePeers,
    onlinePeers,
    hasPairedPeers,
    syncRequest,
    notice,
    isSyncInFlight,
    lastSyncAt,
    problem,
    setProblem,
    testing,
    probe,
    waitState,
    peerTimedOut,
    stopPeerWait,
    resetProbeState,
    handleTestSync,
    handleRequestSync,
    handleCancelSync,
  };
}
