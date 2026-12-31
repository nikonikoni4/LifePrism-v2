import { useState } from 'react';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Activity, RefreshCw, X } from 'lucide-react';
import type { CardProps } from '@renderer/shared/widgets';
import { Loading, clock } from '@renderer/shared/ui/Summary';
import { useSyncControl } from './useSyncControl';

function resolveStatus(ctrl: ReturnType<typeof useSyncControl>): {
  tone: 'ok' | 'busy' | 'warn' | 'idle' | 'error';
  label: string;
  detail: string;
} {
  const { hostData, hasPairedPeers, onlinePeers, notice, testing, probe, waitState, peerTimedOut } = ctrl;

  if (!hostData?.enabled) {
    return {
      tone: 'warn',
      label: '同步服务未开启',
      detail: '前往「设备与同步」开启局域网同步',
    };
  }
  if (!hasPairedPeers) {
    if (probe?.stage === 'host_failed') {
      return { tone: 'warn', label: '服务异常', detail: probe.message };
    }
    if (probe?.stage === 'host_ready_no_peers') {
      return { tone: 'idle', label: '本机服务就绪', detail: '前往扫码配对 iPhone 后即可同步' };
    }
    return { tone: 'idle', label: '尚未配对手机', detail: '扫码配对后可一键双向同步' };
  }
  if (notice?.action) return notice;
  if (testing) {
    return { tone: 'busy', label: '正在检测连接…', detail: '核验本机服务与手机可达性' };
  }
  if (waitState) {
    return {
      tone: 'busy',
      label: `等待手机握手（${waitState.secondsLeft} 秒）`,
      detail: '请确认 iPhone 已打开 LifePrism',
    };
  }
  if (probe?.stage === 'host_failed') {
    return { tone: 'warn', label: '本机服务未就绪', detail: probe.message };
  }
  if (probe?.stage === 'host_ready_awaiting_peer') {
    return {
      tone: 'warn',
      label: peerTimedOut ? '未收到手机响应' : '未验证手机连通',
      detail: '请确认手机已打开应用、同 Wi-Fi 且防火墙已放行',
    };
  }
  if (probe?.stage === 'peer_verified') {
    return {
      tone: 'ok',
      label: '手机端连通正常',
      detail: `${probe.verifiedPeerName ?? '手机'}${probe.verifiedPeerIp ? ` · ${probe.verifiedPeerIp}` : ''}`,
    };
  }
  if (notice) return notice;
  if (onlinePeers.length > 0) {
    return {
      tone: 'ok',
      label: `${onlinePeers[0]!.display_name} 在线`,
      detail: ctrl.lastSyncAt ? `上次同步 ${clock(ctrl.lastSyncAt)}` : '随时可发起双向同步',
    };
  }
  return {
    tone: 'idle',
    label: `已配对 ${ctrl.activePeers[0]?.display_name ?? 'iPhone'}`,
    detail: ctrl.lastSyncAt ? `上次同步 ${clock(ctrl.lastSyncAt)}` : '点击测试连接或立即同步',
  };
}

export function SyncHomeCard({ widget, frame, nav }: CardProps) {
  const ctrl = useSyncControl();
  const wide = widget.size === 'm';

  return frame({
    name: '设备同步',
    target: { targetId: 'settings.home', params: { tab: 'sync' } },
    children: (
      <SyncHomeBody
        ctrl={ctrl}
        wide={wide}
        openSync={() => nav.pushTarget({ targetId: 'settings.home', params: { tab: 'sync' } })}
      />
    ),
  });
}

function SyncHomeBody({
  ctrl,
  wide,
  openSync,
}: {
  ctrl: ReturnType<typeof useSyncControl>;
  wide: boolean;
  openSync: () => void;
}) {
  const [busy, setBusy] = useState(false);
  const [result, setResult] = useState('');
  const s3 = ctrl.storage.data;
  if (ctrl.storage.isLoading) return <Loading failed={false} retry={ctrl.storage.refetch} />;
  if (s3?.enabled && !s3.prefer_lan) {
    return (
      <div>
        <p>对象存储 · 待发布 {s3.pending}</p>
        <button
          className="lp-pill lp-primary"
          disabled={busy}
          onClick={() => {
            setBusy(true);
            void requestSettings({ kind: 's3', action: 'sync', data: {} })
              .then((result) => {
                setResult(result.writable ? '同步完成' : '已拉取云端更新');
                void ctrl.storage.refetch();
              })
              .catch(() => setResult('未能同步，请检查设置'))
              .finally(() => setBusy(false));
          }}
        >
          {busy ? '同步中…' : s3.writable ? '立即同步' : '仅拉取更新'}
        </button>
        <p>{result}</p>
      </div>
    );
  }
  if (!ctrl.host.data && !ctrl.host.isError) {
    return <Loading failed={false} retry={ctrl.host.refetch} />;
  }
  if (ctrl.host.isError && !ctrl.host.data) {
    return <Loading failed={true} retry={ctrl.host.refetch} />;
  }

  const status = resolveStatus(ctrl);
  const tone = status.tone === 'error' ? 'warn' : status.tone;
  const canSync = Boolean(ctrl.hostData?.enabled && ctrl.hasPairedPeers && !ctrl.testing && !ctrl.waitState);
  const recentEvents = (ctrl.history.data?.events ?? []).slice(0, 3);

  const primaryAction =
    !ctrl.hostData?.enabled || !ctrl.hasPairedPeers ? (
      <button className="lp-pill lp-primary" onClick={openSync}>
        <RefreshCw className="lp-i" />
        {ctrl.hostData?.enabled ? '扫码配对' : '前往开启'}
      </button>
    ) : ctrl.notice?.action ? (
      <button className="lp-pill lp-sync-cancel" onClick={() => void ctrl.handleCancelSync()}>
        <X className="lp-i" />
        {ctrl.notice.action}
      </button>
    ) : (
      <button
        className="lp-pill lp-primary"
        disabled={!canSync || ctrl.isSyncInFlight}
        onClick={() => void ctrl.handleRequestSync()}
      >
        <RefreshCw className="lp-i" />
        立即同步
      </button>
    );

  const secondaryAction = ctrl.waitState ? (
    <button className="lp-pill" onClick={ctrl.stopPeerWait}>
      <X className="lp-i" />
      停止等待
    </button>
  ) : (
    <button
      className="lp-pill"
      disabled={ctrl.testing || ctrl.isSyncInFlight}
      onClick={() => void ctrl.handleTestSync()}
    >
      <Activity className="lp-i" />
      {ctrl.testing ? '检测中…' : ctrl.probe?.stage === 'host_ready_awaiting_peer' ? '重新测试' : '测试连接'}
    </button>
  );

  return (
    <div className="lp-sync-card">
      <div className="lp-sync-main">
        <div className="lp-sync-status">
          <i className={'lp-sync-dot ' + tone} aria-hidden="true" />
          <strong className={tone === 'ok' || tone === 'warn' ? tone : ''}>{status.label}</strong>
        </div>
        <p className="lp-sync-detail">{ctrl.problem || status.detail}</p>
        <div className="lp-sync-actions">
          {primaryAction}
          {secondaryAction}
        </div>
      </div>

      {wide && (
        <div className="lp-extra lp-sync-extra">
          <div className="extra-label">
            最近同步
            <span>{ctrl.activePeers.length ? `${ctrl.activePeers.length} 台设备` : '未配对'}</span>
          </div>
          {recentEvents.length > 0 ? (
            <ul className="lp-sync-events">
              {recentEvents.map((ev, idx) => (
                <li key={idx}>
                  <span className="lp-sync-ev-name">
                    {ev.device} · {ev.operation === 'pull' ? '拉取' : '推送'}
                  </span>
                  <span className={ev.status >= 200 && ev.status < 300 ? 'ok' : 'warn'}>{clock(ev.at)}</span>
                </li>
              ))}
            </ul>
          ) : (
            <div className="lp-sub">
              {ctrl.hostData?.enabled && ctrl.chosenAddress
                ? `局域网 ${ctrl.chosenAddress}:${ctrl.hostData.port}`
                : '同步记录将在首次同步后显示'}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
