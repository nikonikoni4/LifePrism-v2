import { useEffect, useRef, useState } from 'react';
import {
  Activity,
  AlertTriangle,
  CheckCircle2,
  ChevronDown,
  Clock,
  Laptop,
  QrCode,
  RefreshCw,
  Smartphone,
  Wifi,
  XCircle,
} from 'lucide-react';
import type { Results } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Panel, Row, Switch, Load, Modal, message, useSettings } from './parts';
import type { ShellProps } from './System';
import { ObjectStorage } from './ObjectStorage';
import { ProviderTransfer } from './ProviderTransfer';
import { useSyncControl } from './useSyncControl';

const time = (s: string) => new Date(s).toLocaleString('zh-CN', { hour12: false });

function Pair({
  value,
  addresses,
  chosen,
  switching,
  onSwitchAddress,
  close,
}: {
  value: Results['pair'];
  addresses: string[];
  chosen: string;
  switching: boolean;
  onSwitchAddress: (next: string) => void;
  close: () => void;
}) {
  const [now, tick] = useState(Date.now());
  useEffect(() => {
    const timer = setInterval(() => tick(Date.now()), 1000);
    return () => clearInterval(timer);
  }, []);
  const left = Math.ceil((Date.parse(value.expires_at) - now) / 1000);

  return (
    <Modal title="扫码配对手机" onClose={close}>
      {left <= 0 ? (
        <p>配对码已过期，请关闭后重新生成。</p>
      ) : (
        <>
          <p>
            在 iPhone 打开「设置 → 配对与同步 → 扫码配对」扫描下方二维码，剩余 {left} 秒。
          </p>
          <img className="qr" alt="一次性配对二维码" src={'data:image/png;base64,' + value.png} />
          {addresses.length > 1 && (
            <label className="field" style={{ marginTop: 10 }}>
              <span>若手机扫不到，可切换局域网网卡地址</span>
              <select
                aria-label="二维码局域网地址"
                value={chosen}
                disabled={switching}
                onChange={(e) => onSwitchAddress(e.target.value)}
              >
                {addresses.map((a) => (
                  <option key={a} value={a}>
                    {a}
                  </option>
                ))}
              </select>
            </label>
          )}
          <details>
            <summary>
              备用配对信息
              <ChevronDown />
            </summary>
            <p className="small">{value.url}</p>
            <code>{value.pair_code}</code>
          </details>
        </>
      )}
    </Modal>
  );
}

export function Sync({ shell, update, busy }: ShellProps) {
  const [address, setAddress] = useState('');
  const [loading, setLoading] = useState(false);
  const [qr, setQR] = useState<{ image: Results['pair']; previous: string[] }>();
  const openStorageTransfer = useRef<(peerId: string) => void>(null);
  const [target, setTarget] = useState<string>();
  const device = useSettings('device');
  const [deviceDraft, setDeviceDraft] = useState<string | null>(null);
  const [deviceSavedNotice, setDeviceSavedNotice] = useState('');

  const ctrl = useSyncControl(address);
  const {
    host,
    peers,
    history,
    hostData: data,
    addresses,
    chosenAddress: chosen,
    hasPairedPeers,
    syncRequest,
    notice,
    isSyncInFlight,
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
  } = ctrl;

  const recipient = peers.data?.find((p) => p.peer_id === target && !p.is_revoked);
  const paired = qr && peers.data?.find((peer) => !qr.previous.includes(peer.peer_id));

  async function run(action: () => Promise<unknown>) {
    setProblem('');
    setLoading(true);
    try {
      await action();
      await Promise.all([host.refetch(), peers.refetch(), history.refetch()]);
    } catch (e) {
      setProblem(message(e));
    } finally {
      setLoading(false);
    }
  }

  async function openPairingQR(targetAddress: string) {
    await run(async () => {
      const previous = peers.data?.map((peer) => peer.peer_id) ?? [];
      const image = await requestSettings({ kind: 'pair', address: targetAddress });
      setQR({ image, previous });
    });
  }

  const canSync = Boolean(data?.enabled && hasPairedPeers && !loading && !busy && !testing);
  const currentDeviceName = device.data?.device_name ?? '';
  const editedDeviceName = deviceDraft ?? currentDeviceName;
  const trimmedDeviceName = editedDeviceName.trim();
  const deviceNameDirty =
    Boolean(device.data) && trimmedDeviceName.length > 0 && trimmedDeviceName !== currentDeviceName;
  const knownLabelByInstance = new Map(
    (device.data?.known_devices ?? []).map((item) => [item.instance_id, item.resolved_label]),
  );

  async function saveDeviceName() {
    if (!deviceNameDirty) return;
    setDeviceSavedNotice('');
    await run(async () => {
      const updated = await requestSettings({
        kind: 'setDeviceName',
        data: { device_name: trimmedDeviceName },
      });
      setDeviceDraft(updated.device_name);
      setDeviceSavedNotice('已保存本机设备名称');
      await device.refetch();
    });
  }

  return (
    <>
      <header className="sync-heading">
        <div>
          <h1>设备与同步</h1>
          <p>在这里设置云端同步，或用局域网直接连接 iPhone。</p>
        </div>
        <div className="flex">
          {notice?.action ? (
            <button disabled={loading || busy} onClick={() => void handleCancelSync()}>
              <XCircle />
              {notice.action}
            </button>
          ) : (
            <button
              disabled={!canSync || isSyncInFlight}
              title={
                !data?.enabled
                  ? '请先开启局域网同步服务'
                  : !hasPairedPeers
                    ? '请先扫码配对 iPhone'
                    : '通知已配对的 iPhone 执行双向同步'
              }
              onClick={() => void handleRequestSync()}
            >
              <RefreshCw />
              局域网同步
            </button>
          )}
          <button
            disabled={testing || loading || busy || isSyncInFlight}
            onClick={() => void handleTestSync(chosen)}
          >
            <Activity />
            {testing ? '正在测试…' : '测试局域网连接'}
          </button>
          <button
            disabled={!chosen || !data?.enabled || !peers.data || loading || busy}
            className={hasPairedPeers ? undefined : 'primary'}
            onClick={() => void openPairingQR(chosen)}
          >
            <QrCode />
            扫码配对
          </button>
        </div>
      </header>

      {problem && (
        <p role="alert" className="danger">
          {problem}
        </p>
      )}

      <ObjectStorage lanEnabled={!!data?.enabled} storageError={ctrl.storage.error} openTransferRef={openStorageTransfer} status={ctrl.storage.data} peers={ctrl.activePeers} refresh={ctrl.storage.refetch} />
      <Panel title="本机设备信息">
        {device.error ? (
          <Load error={device.error} />
        ) : (
          <Row
            label="本机名称"
            description={
              device.data
                ? `实例标识 ${device.data.instance_id} · 修改名称不影响配对关系与同步进度`
                : '正在读取本机设备标识…'
            }
            icon={<Laptop />}
          >
            <div className="flex">
              <input
                type="text"
                aria-label="本机设备名称"
                maxLength={64}
                disabled={!device.data || loading || busy}
                value={editedDeviceName}
                placeholder="输入本机名称"
                onChange={(e) => {
                  setDeviceDraft(e.target.value);
                  setDeviceSavedNotice('');
                }}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && deviceNameDirty && !loading && !busy) {
                    e.preventDefault();
                    void saveDeviceName();
                  }
                }}
              />
              <button
                disabled={!deviceNameDirty || loading || busy}
                onClick={() => void saveDeviceName()}
              >
                保存名称
              </button>
            </div>
          </Row>
        )}
        {deviceSavedNotice && (
          <p role="status" className="small green">
            {deviceSavedNotice}
          </p>
        )}
      </Panel>

      <Panel title="局域网同步">
        <Row
          label="同步服务"
          description={
            data?.enabled
              ? chosen
                ? `运行中 · ${chosen}:${data.port}（手机连同一 Wi-Fi 后点击「扫码配对」）`
                : '服务已启动，但暂未发现局域网 IP 地址'
              : '开启后即可用手机扫码配对并双向同步日记、心情、聊天与媒体。'
          }
          icon={<Wifi />}
        >
          <Switch
            label="同步服务"
            disabled={busy}
            value={shell.sync}
            onChange={(v) => {
              resetProbeState();
              update('sync', v);
            }}
          />
        </Row>

        {host.error && <Load error={host.error} />}
        {data?.error_detail && <p className="danger">{data.error_detail}</p>}

        {syncRequest && notice && (
          <div className="row" role="status">
            <div className="flex" style={{ alignItems: 'flex-start' }}>
              {notice.tone === 'ok' ? (
                <CheckCircle2 className="green" />
              ) : notice.tone === 'error' ? (
                <XCircle className="danger" />
              ) : notice.tone === 'warn' ? (
                <AlertTriangle style={{ color: '#b4690e' }} />
              ) : (
                <Clock style={{ color: 'var(--blue)' }} />
              )}
              <div>
                <h3 className={notice.tone === 'ok' ? 'green' : notice.tone === 'error' ? 'danger' : undefined}>
                  {notice.label}
                </h3>
                <p>
                  {syncRequest.state === 'completed' && syncRequest.peer_name && `${syncRequest.peer_name} · `}
                  {notice.detail}
                  {syncRequest.completed_at && `（${time(syncRequest.completed_at)}）`}
                </p>
              </div>
            </div>
          </div>
        )}

        {probe && (
          <div className="row" role="status">
            <div className="flex" style={{ alignItems: 'flex-start' }}>
              {probe.stage === 'peer_verified' ? (
                <CheckCircle2 className="green" />
              ) : probe.stage === 'host_failed' ? (
                <XCircle className="danger" />
              ) : waitState ? (
                <Clock style={{ color: 'var(--blue)' }} />
              ) : probe.stage === 'host_ready_no_peers' ? (
                <Wifi style={{ color: 'var(--blue)' }} />
              ) : (
                <AlertTriangle style={{ color: '#b4690e' }} />
              )}
              <div>
                {probe.stage === 'peer_verified' ? (
                  <>
                    <h3 className="green">手机端连通正常</h3>
                    <p>{probe.message}</p>
                  </>
                ) : probe.stage === 'host_failed' ? (
                  <>
                    <h3 className="danger">本机同步服务未就绪</h3>
                    <p>{probe.message}</p>
                  </>
                ) : probe.stage === 'host_ready_no_peers' ? (
                  <>
                    <h3>本机同步服务就绪</h3>
                    <p>{probe.message}</p>
                  </>
                ) : waitState ? (
                  <>
                    <h3>
                      本机服务就绪，正在等待手机握手验证（剩余 {waitState.secondsLeft} 秒）
                    </h3>
                    <p>
                      本机自检不代表手机可达。请在 iPhone 打开 LifePrism（或点击「测试连接」），收到真实握手后即确认连通。
                    </p>
                  </>
                ) : (
                  <>
                    <h3 style={{ color: '#9a5b0c' }}>
                      {peerTimedOut
                        ? '本机同步服务正常，但尚未收到手机响应'
                        : '本机同步服务就绪（未验证手机连通）'}
                    </h3>
                    <p>{probe.message}</p>
                    <p className="small" style={{ marginTop: 6 }}>
                      排查建议：① 确认 iPhone 当前已打开 LifePrism；② 确认手机与电脑在同一 Wi-Fi 且未开启路由器 AP 隔离；③ 确认 Windows 防火墙已放行 TCP 端口{' '}
                      {probe.port ?? data?.port ?? ''}（当前地址 {probe.url ?? chosen}）；④ 若电脑刚切换网络，请在手机端点击「重新连接」。
                    </p>
                  </>
                )}
              </div>
            </div>
            {waitState && (
              <button className="plain sub" onClick={stopPeerWait}>
                停止等待
              </button>
            )}
          </div>
        )}

        {data?.enabled && (
          <details>
            <summary>
              高级网络与证书信息
              <span>{chosen ? `${chosen}:${data.port}` : '未检测到地址'}</span>
              <ChevronDown />
            </summary>
            <Row label="本机局域网地址" description={`HTTPS 端口 ${data.port}`}>
              <div className="flex">
                {chosen ? (
                  <select
                    aria-label="本机地址"
                    value={chosen}
                    onChange={(e) => {
                      setAddress(e.target.value);
                      resetProbeState();
                    }}
                  >
                    {addresses.map((a) => (
                      <option key={a}>{a}</option>
                    ))}
                  </select>
                ) : (
                  <span className="danger">未发现可用地址</span>
                )}
                <button
                  className="plain sub"
                  disabled={loading}
                  onClick={() => void run(() => requestSettings({ kind: 'network' }))}
                >
                  <RefreshCw />
                  刷新
                </button>
              </div>
            </Row>
            <Row label="mDNS 广播" description={data.mdns_service_name || '未广播'}>
              <span className="small">{data.mdns_service_type}</span>
            </Row>
            <Row label="TLS 证书指纹" description={<code>{data.tls_fingerprint}</code>} />
          </details>
        )}
      </Panel>

      <Panel title="已配对设备">
        {peers.error ? (
          <Load error={peers.error} />
        ) : peers.data?.length ? (
          peers.data.map((peer) => (
            <Row
              key={peer.peer_id}
              label={
                <span className="flex" style={{ gap: 8 }}>
                  <span>{knownLabelByInstance.get(peer.peer_instance_id) ?? peer.display_name}</span>
                  {peer.is_online && (
                    <span className="small green" style={{ display: 'inline-flex', alignItems: 'center', gap: 5 }}>
                      <i className="dot" />
                      在线
                    </span>
                  )}
                </span>
              }
              description={
                peer.last_sync_at
                  ? '上次同步 ' + time(peer.last_sync_at)
                  : peer.last_activity_at
                    ? '最近握手 ' +
                      time(peer.last_activity_at) +
                      (peer.last_remote_ip ? ' · ' + peer.last_remote_ip : '')
                    : peer.last_seen_at
                      ? '最近活动 ' + time(peer.last_seen_at)
                      : '配对于 ' + time(peer.created_at)
              }
              icon={<Smartphone />}
            >
              <div className="options sync-peer-buttons">
              <button
                disabled={loading || !data?.enabled || peer.is_revoked}
                onClick={() => setTarget(peer.peer_id)}
              >
                发送模型配置
              </button>
              <button
                disabled={loading || peer.is_revoked}
                onClick={() => openStorageTransfer.current?.(peer.peer_id)}
              >
                发送对象存储配置
              </button>
              <button
                disabled={loading}
                className="danger"
                onClick={() => {
                  if (
                    window.confirm(
                      '确认撤销与 ' + peer.display_name + ' 的配对？再次同步前需要重新扫码配对。',
                    )
                  )
                    void run(() => requestSettings({ kind: 'revoke', peer: peer.peer_id }));
                }}
              >
                撤销配对
              </button>
              </div>
            </Row>
          ))
        ) : (
          <p className="small">暂无已配对设备，点击右上角「扫码配对」添加 iPhone。</p>
        )}
      </Panel>

      {history.error || (history.data?.events.length ?? 0) > 0 ? (
        <Panel title="最近同步记录">
          {history.error ? (
            <Load error={history.error} />
          ) : (
            history.data?.events.slice(0, 8).map((e, i) => (
              <Row
                key={i}
                label={e.device + ' · ' + (e.operation === 'pull' ? '手机拉取' : '手机推送')}
                description={
                  (e.channel === 's3' ? '对象存储 · ' : '局域网 · ') + time(e.at)
                }
              >
                {e.status >= 200 && e.status < 300 ? (
                  <span className="green">成功</span>
                ) : (
                  <span className="danger">失败 · HTTP {e.status}</span>
                )}
              </Row>
            ))
          )}
        </Panel>
      ) : null}

      {recipient && (
        <ProviderTransfer
          key={recipient.peer_id}
          peer={recipient}
          close={() => setTarget(undefined)}
        />
      )}
      {paired ? (
        <Modal title="配对成功" onClose={() => setQR(undefined)}>
          <p>已连接 {paired.display_name}，现在可以在电脑或手机端点击「立即同步」。</p>
          <button
            onClick={() => {
              setQR(undefined);
              setTarget(paired.peer_id);
            }}
          >
            发送模型配置
          </button>
          <button className="primary" onClick={() => setQR(undefined)}>
            完成
          </button>
        </Modal>
      ) : (
        qr && (
          <Pair
            value={qr.image}
            addresses={addresses}
            chosen={chosen}
            switching={loading}
            onSwitchAddress={(next) => {
              setAddress(next);
              resetProbeState();
              void openPairingQR(next);
            }}
            close={() => setQR(undefined)}
          />
        )
      )}
    </>
  );
}
