import { useEffect, useState } from 'react';
import {
  Activity,
  ArrowLeft,
  ChevronRight,
  Cloud,
  Ellipsis,
  History,
  Pencil,
  Plus,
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
import { StorageTransfer } from './StorageTransfer';
import { storageMessage } from './storageConnection';
import './syncCards.css';
import { ObjectStorage, ProbeNotice, cloudProblem } from './ObjectStorage';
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
          <p>在 iPhone 打开「设置 → 配对与同步 → 扫码配对」扫描下方二维码，剩余 {left} 秒。</p>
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

  const [page, setPage] = useState<'home' | 'cloud' | 'lan' | 'history'>('home');
  const [editingName, setEditingName] = useState(false);
  const [more, setMore] = useState<string>();
  const [initialPage, setInitialPage] = useState<'lost' | 'keys'>();
  const [grantTo, setGrantTo] = useState<string>();
  const [report, setReport] = useState('');
  const [working, setWorking] = useState('');
  const storage = ctrl.storage.data;
  const cloud = !!storage?.enabled && !storage.prefer_lan;
  const locked = !!working || loading || busy || isSyncInFlight || testing;
  const morePeer = ctrl.activePeers.find((p) => p.peer_id === more);
  const granting = ctrl.activePeers.find((p) => p.peer_id === grantTo);
  const go = (next: typeof page) => {
    setProblem('');
    setReport('');
    resetProbeState();
    setInitialPage(undefined);
    setPage(next);
  };
  async function storageAction(
    action: 'channel' | 'auto' | 'sync',
    fields: { prefer_lan?: boolean; auto?: boolean } = {},
  ) {
    if (locked) return;
    setWorking(action);
    setReport('');
    setProblem('');
    resetProbeState();
    try {
      const result = await requestSettings({ kind: 's3', action, data: fields });
      if (action === 'sync') setReport(result.writable ? '云端同步完成' : '已拉取云端更新');
      await Promise.all([ctrl.storage.refetch(), history.refetch()]);
    } catch (e) {
      setProblem(storageMessage(e));
    } finally {
      setWorking('');
    }
  }
  function choose(useCloud: boolean) {
    if (useCloud && ctrl.storage.error) {
      void ctrl.storage.refetch();
      return;
    }
    if (useCloud && !storage?.enabled) {
      go('cloud');
      return;
    }
    if (!useCloud && !data?.enabled) {
      go('lan');
      return;
    }
    if (useCloud !== cloud) void storageAction('channel', { prefer_lan: !useCloud });
  }
  function addPhone() {
    if (!data?.enabled || !chosen) {
      go('lan');
      return;
    }
    void openPairingQR(chosen);
  }
  const testButton = (
    <button
      className="plain sub"
      aria-label="测试局域网连接"
      disabled={!data?.enabled || locked}
      onClick={() => void handleTestSync(chosen)}
    >
      <Activity />
      {testing ? '正在测试…' : '测试连接'}
    </button>
  );
  const statusButton = notice?.action ? (
    <button disabled={loading} onClick={() => void handleCancelSync()}>
      <XCircle />
      {notice.action}
    </button>
  ) : null;
  const lanFeedback = (
    <>
      {' '}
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
                  <h3>本机服务就绪，正在等待手机握手验证（剩余 {waitState.secondsLeft} 秒）</h3>
                  <p>
                    本机自检不代表手机可达。请在 iPhone 打开
                    LifePrism（或点击「测试连接」），收到真实握手后即确认连通。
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
                    排查建议：① 确认 iPhone 当前已打开 LifePrism；② 确认手机与电脑在同一 Wi-Fi 且未开启路由器
                    AP 隔离；③ 确认 Windows 防火墙已放行 TCP 端口 {probe.port ?? data?.port ?? ''}（当前地址{' '}
                    {probe.url ?? chosen}）；④ 若电脑刚切换网络，请在手机端点击「重新连接」。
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
    </>
  );
  const timeCloud = history.data?.events.find(
    (e) => e.channel === 's3' && e.status >= 200 && e.status < 300,
  )?.at;
  const setup = storage?.location;
  const needsProbe = storage?.probe_mode === 'untested' || storage?.probe_mode === 'blocked';
  const canOffer =
    cloud &&
    storage?.writable &&
    !storage.halt &&
    storage.freeze === 'none' &&
    !needsProbe &&
    ['idle', 'none'].includes(storage.restore);
  const note = storage && cloud ? cloudProblem(storage) : '';
  const objectLabel = setup
    ? setup.bucket + (setup.prefix ? '/' + setup.prefix : '') + ' · ' + setup.region
    : storage?.enabled
      ? '已绑定'
      : storage?.state === 'UNCONFIGURED'
        ? '未配置对象存储'
        : '继续设置';
  const pairButton = (
    <button
      className={hasPairedPeers ? 'plain sub' : 'primary'}
      disabled={locked || !peers.data}
      onClick={addPhone}
    >
      {hasPairedPeers ? <Plus /> : <QrCode />}添加手机
    </button>
  );
  const showLAN = !cloud || !!notice?.action;
  return (
    <div className="device-sync">
      {page === 'home' ? (
        <header className="ds-heading">
          <h1>设备与同步</h1>
          <button
            className="plain"
            aria-label="修改本机名称"
            onClick={() => {
              setEditingName(true);
              setDeviceSavedNotice('');
              setDeviceDraft(null);
            }}
          >
            <Laptop />
            {currentDeviceName ? currentDeviceName + ' · 本机' : '本机'}
            <Pencil />
          </button>
        </header>
      ) : page === 'cloud' ? null : (
        <div className="ds-back">
          <button className="plain sub" onClick={() => go('home')}>
            <ArrowLeft />
            返回
          </button>
        </div>
      )}
      {problem && (
        <p role="alert" className="danger">
          {problem}
        </p>
      )}
      {page === 'home' && (
        <>
          <div className="ds-grid" role="group" aria-label="同步方式">
            <button
              className="ds-choice"
              aria-label="云端同步"
              aria-pressed={cloud}
              disabled={locked || ctrl.storage.isLoading}
              onClick={() => choose(true)}
            >
              <span className="ds-icon">
                <Cloud />
              </span>
              <span>
                <strong>云端同步</strong>
                <small>
                  {ctrl.storage.error ? '读取失败，点击重试' : !storage ? '读取中…' : objectLabel}
                </small>
              </span>
              {storage?.enabled ? (
                <i />
              ) : (
                <span className="ds-link">
                  配置
                  <ChevronRight />
                </span>
              )}
            </button>
            <button
              className="ds-choice"
              aria-label="局域网同步"
              aria-pressed={!cloud && !!data?.enabled}
              disabled={locked || ctrl.storage.isLoading}
              onClick={() => choose(false)}
            >
              <span className="ds-icon">
                <Wifi />
              </span>
              <span>
                <strong>局域网同步</strong>
                <small>{data?.enabled ? '同一 Wi-Fi 下直连手机' : '开启服务后可扫码配对'}</small>
              </span>
              {data?.enabled ? (
                <i />
              ) : (
                <span className="ds-link">
                  开启
                  <ChevronRight />
                </span>
              )}
            </button>
          </div>
          <div className="ds-bar">
            <span className="ds-state" role="status">
              {working
                ? '正在处理…'
                : report ||
                  (cloud && storage
                    ? note ||
                      (storage.pending
                        ? storage.pending + ' 条更改待上传'
                        : timeCloud
                          ? '云端上次同步 · ' + time(timeCloud)
                          : '暂无待上传的更改')
                    : !data?.enabled
                      ? '局域网服务未开启'
                      : !chosen
                        ? '未检测到局域网地址，请检查网络'
                        : !hasPairedPeers
                          ? '请先添加手机'
                          : ctrl.lastSyncAt
                            ? '局域网上次同步 · ' + time(ctrl.lastSyncAt)
                            : '已配对，可测试连接')}
            </span>
            <div className="flex">
              {statusButton ||
                (cloud && storage ? (
                  <>
                    {storage.writable && (
                      <>
                        <span>自动同步</span>
                        <Switch
                          label="自动同步"
                          value={storage.auto}
                          disabled={locked}
                          onChange={(auto) => void storageAction('auto', { auto })}
                        />
                      </>
                    )}
                    {needsProbe ? (
                      <button onClick={() => go('cloud')}>检查连接</button>
                    ) : (
                      <button
                        disabled={
                          locked ||
                          !!storage.halt ||
                          storage.freeze !== 'none' ||
                          !['none', 'idle'].includes(storage.restore)
                        }
                        onClick={() => void storageAction('sync')}
                      >
                        <RefreshCw />
                        {storage.writable ? '立即同步' : '仅拉取更新'}
                      </button>
                    )}
                  </>
                ) : data?.enabled ? (
                  <>
                    {testButton}
                    {hasPairedPeers && (
                      <button
                        className="primary"
                        disabled={!canSync || locked || !!waitState || ctrl.storage.isLoading}
                        onClick={() => void handleRequestSync()}
                      >
                        <RefreshCw />
                        立即同步
                      </button>
                    )}
                  </>
                ) : null)}
            </div>
          </div>
          {cloud && storage && <ProbeNotice status={storage} />}
          {showLAN && lanFeedback}
          {host.error && <Load error={host.error} />}
          {data?.error_detail && <p className="danger">{data.error_detail}</p>}
          <div className="ds-group">
            <h2>我的手机</h2>
            {hasPairedPeers && pairButton}
          </div>
          <section className="panel ds-list">
            {peers.error ? (
              <Load error={peers.error} />
            ) : hasPairedPeers ? (
              ctrl.activePeers.map((peer) => {
                const authorized = storage?.authorized_devices?.includes(peer.peer_instance_id);
                const pending = storage?.pending_transfers?.some((x) => x.peer_id === peer.peer_id);

                return (
                  <Row
                    key={peer.peer_id}
                    icon={<Smartphone />}
                    label={knownLabelByInstance.get(peer.peer_instance_id) ?? peer.display_name}
                    description={[
                      '已配对',
                      peer.is_online ? '在线' : '',
                      authorized
                        ? '已授权云端同步'
                        : cloud
                          ? '未授权云端同步'
                          : peer.last_sync_at
                            ? '上次同步 ' + time(peer.last_sync_at)
                            : '',
                    ]
                      .filter(Boolean)
                      .join(' · ')}
                  >
                    <div className="flex">
                      {(pending || (canOffer && !authorized)) && (
                        <button
                          className="primary"
                          disabled={locked}
                          onClick={() => setGrantTo(peer.peer_id)}
                        >
                          {pending ? '等待手机领取' : '授权云端同步'}
                        </button>
                      )}
                      <button
                        className="plain"
                        aria-label={'管理 ' + peer.display_name}
                        onClick={() => setMore(peer.peer_id)}
                      >
                        <Ellipsis />
                      </button>
                    </div>
                  </Row>
                );
              })
            ) : (
              <Row icon={<Smartphone />} label="还没有配对手机" description="将手机与电脑连接到同一 Wi-Fi。">
                {pairButton}
              </Row>
            )}
          </section>
          <div className="ds-group">
            <h2>同步设置</h2>
          </div>
          <section className="panel ds-list">
            <button onClick={() => go('cloud')}>
              <Cloud />
              对象存储<small>{storage?.enabled ? objectLabel : '未连接'}</small>
              <ChevronRight />
            </button>
            <button onClick={() => go('lan')}>
              <Wifi />
              局域网<small>{data?.enabled ? '已开启' : '已关闭'}</small>
              <ChevronRight />
            </button>
            <button onClick={() => go('history')}>
              <History />
              同步记录
              <small />
              <ChevronRight />
            </button>
          </section>
        </>
      )}
      {morePeer && (
        <Modal title={morePeer.display_name} onClose={() => setMore(undefined)}>
          <div className="ds-list">
            <button
              disabled={!data?.enabled}
              onClick={() => {
                setMore(undefined);
                setTarget(morePeer.peer_id);
              }}
            >
              发送模型配置
            </button>
            <button
              className="danger"
              onClick={() => {
                if (
                  window.confirm('解除与 ' + morePeer.display_name + ' 的局域网配对？已有云端授权仍然有效。')
                ) {
                  setMore(undefined);
                  void run(() => requestSettings({ kind: 'revoke', peer: morePeer.peer_id }));
                }
              }}
            >
              解除局域网配对
            </button>
          </div>
        </Modal>
      )}
      {granting && storage && (
        <StorageTransfer
          key={granting.peer_id}
          peer={granting}
          status={storage}
          refresh={ctrl.storage.refetch}
          enabled={!!data?.enabled}
          openRecovery={() => {
            setGrantTo(undefined);
            go('cloud');
            setInitialPage(storage.recovery_saved ? 'keys' : 'lost');
          }}
          openLan={() => {
            setGrantTo(undefined);
            go('lan');
          }}
          close={() => setGrantTo(undefined)}
        />
      )}
      {page === 'cloud' && (
        <ObjectStorage
          initialPage={initialPage}
          onBack={() => go('home')}
          storageError={ctrl.storage.error}
          status={storage}
          refresh={ctrl.storage.refetch}
        />
      )}
      {editingName && (
        <Modal title="修改本机名称" onClose={() => setEditingName(false)}>
          {' '}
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
        </Modal>
      )}
      {page === 'lan' && (
        <>
          {' '}
          <Panel title="局域网同步">
            <Row
              label="同步服务"
              description={
                data?.enabled
                  ? chosen
                    ? `运行中 · ${chosen}:${data.port}（手机连同一 Wi-Fi 后返回后点击「添加手机」）`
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

            {data?.enabled && (
              <div className="flex">
                {testButton}
                {statusButton}
              </div>
            )}
            {lanFeedback}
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
        </>
      )}
      {page === 'history' && (
        <>
          {' '}
          {history.error || (history.data?.events.length ?? 0) > 0 ? (
            <Panel title="最近同步记录">
              {history.error ? (
                <Load error={history.error} />
              ) : (
                history.data?.events.slice(0, 8).map((e, i) => (
                  <Row
                    key={i}
                    label={e.device + ' · ' + (e.operation === 'pull' ? '手机拉取' : '手机推送')}
                    description={(e.channel === 's3' ? '对象存储 · ' : '局域网 · ') + time(e.at)}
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
          ) : (
            <p>暂无同步记录</p>
          )}
        </>
      )}
      {recipient && (
        <ProviderTransfer key={recipient.peer_id} peer={recipient} close={() => setTarget(undefined)} />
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
          {canOffer && !storage.authorized_devices?.includes(paired.peer_instance_id) && (
            <button
              className="primary"
              onClick={() => {
                setQR(undefined);
                setGrantTo(paired.peer_id);
              }}
            >
              授权云端同步
            </button>
          )}
          <button onClick={() => setQR(undefined)}>完成</button>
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
    </div>
  );
}
