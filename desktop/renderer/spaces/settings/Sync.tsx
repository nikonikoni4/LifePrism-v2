import { useEffect, useState } from 'react';
import { QrCode, RefreshCw, Smartphone, Wifi } from 'lucide-react';
import type { Results } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Panel, Row, Switch, Load, Modal, useSettings, message } from './parts';
import type { ShellProps } from './System';
const time = (s: string) => new Date(s).toLocaleString('zh-CN', { hour12: false });
function Pair({ value, close }: { value: Results['pair']; close: () => void }) {
  const [now, tick] = useState(Date.now());
  useEffect(() => {
    const timer = setInterval(() => tick(Date.now()), 1000);
    return () => clearInterval(timer);
  }, []);
  const left = Math.ceil((Date.parse(value.expires_at) - now) / 1000);
  return (
    <Modal title="配对设备" onClose={close}>
      {left <= 0 ? (
        <p>配对码已过期，请重新生成。</p>
      ) : (
        <>
          <p>在同一局域网内使用手机扫码。此码仅供本人配对，有效期剩余 {left} 秒。</p>
          <img className="qr" alt="一次性配对二维码" src={'data:image/png;base64,' + value.png} />
          <p>{value.url}</p>
          <details>
            <summary>手动输入配对码</summary>
            <code>{value.pair_code}</code>
          </details>
        </>
      )}
    </Modal>
  );
}
export function Sync({ shell, update, busy }: ShellProps) {
  const host = useSettings('host'),
    peers = useSettings('peers', 5000),
    history = useSettings('history', 12000);
  const [address, setAddress] = useState(''),
    [problem, setProblem] = useState(''),
    [loading, setLoading] = useState(false);
  const [qr, setQR] = useState<{ image: Results['pair']; previous: string[] }>();
  const paired = qr && peers.data?.find((peer) => !qr.previous.includes(peer.peer_id));
  const data = host.data;
  const chosen = (data?.lan_addresses.includes(address) ? address : data?.lan_addresses[0]) || '';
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
  return (
    <>
      <header>
        <div>
          <h1>设备与同步</h1>
          <p>在同一局域网内配对 iPhone，管理受信任的设备。</p>
        </div>
        <button
          disabled={!chosen || !data?.enabled || !peers.data || loading || busy}
          className="primary"
          onClick={() =>
            void run(async () => {
              const previous = peers.data?.map((peer) => peer.peer_id) ?? [];
              const image = await requestSettings({ kind: 'pair', address: chosen });
              setQR({ image, previous });
            })
          }
        >
          <QrCode />
          配对设备
        </button>
      </header>
      {problem && (
        <p role="alert" className="danger">
          {problem}
        </p>
      )}
      <Panel
        title="局域网服务"
        action={
          <button
            className="plain sub"
            disabled={loading || !data?.enabled}
            onClick={() => void run(() => requestSettings({ kind: 'network' }))}
          >
            <RefreshCw />
            刷新网络
          </button>
        }
      >
        <Row
          label="同步服务"
          description={
            data?.enabled
              ? '服务正在运行。兼容的配对设备会同步整份聊天会话，包括模型推理和工具原文。'
              : '开启后，兼容的配对设备可同步整份聊天会话。关闭后将停止监听局域网端口。'
          }
          icon={<Wifi />}
        >
          <Switch
            label="同步服务"
            disabled={busy}
            value={shell.sync}
            onChange={(v) => update('sync', v)}
          />
        </Row>
        {host.error && <Load error={host.error} />}
        {data?.error_detail && <p className="danger">{data.error_detail}</p>}
        {data?.enabled && (
          <>
            <Row label="本机地址" description={'HTTPS 端口 ' + data.port}>
              {chosen ? (
                <select
                  aria-label="本机地址"
                  value={chosen}
                  onChange={(e) => setAddress(e.target.value)}
                >
                  {data.lan_addresses.map((a) => (
                    <option key={a}>{a}</option>
                  ))}
                </select>
              ) : (
                <span className="danger">未发现可用地址，请刷新网络</span>
              )}
            </Row>
            <Row label="mDNS 广播" description={data.mdns_service_name || '未广播'}>
              <span className="small">{data.mdns_service_type}</span>
            </Row>
            <Row label="TLS 证书指纹" description={<code>{data.tls_fingerprint}</code>} />
          </>
        )}
      </Panel>
      <Panel title="已配对设备">
        {peers.error ? (
          <Load error={peers.error} />
        ) : peers.data?.length ? (
          peers.data.map((peer) => (
            <Row
              key={peer.peer_id}
              label={peer.display_name}
              description={
                peer.last_seen_at
                  ? '上次连接 ' + time(peer.last_seen_at)
                  : '配对于 ' + time(peer.created_at)
              }
              icon={<Smartphone />}
            >
              <button
                disabled={loading}
                className="danger"
                onClick={() => {
                  if (
                    window.confirm(
                      '确认撤销与 ' + peer.display_name + ' 的配对？再次同步前需要重新配对。',
                    )
                  )
                    void run(() => requestSettings({ kind: 'revoke', peer: peer.peer_id }));
                }}
              >
                撤销配对
              </button>
            </Row>
          ))
        ) : (
          <p className="small">暂无已配对设备</p>
        )}
      </Panel>
      <Panel
        title="最近同步请求"
        action={<span className="small">按手机端拉取与推送分别记录</span>}
      >
        {history.error ? (
          <Load error={history.error} />
        ) : history.data?.events.length ? (
          history.data.events.map((e, i) => (
            <Row
              key={i}
              label={e.device + ' · ' + (e.operation === 'pull' ? '拉取更新' : '推送更新')}
              description={time(e.at)}
            >
              {e.status >= 200 && e.status < 300 ? (
                <span className="green">成功</span>
              ) : (
                <span className="danger">失败 · HTTP {e.status}</span>
              )}
            </Row>
          ))
        ) : (
          <p className="small">暂无同步记录</p>
        )}
      </Panel>
      {paired ? (
        <Modal title="配对成功" onClose={() => setQR(undefined)}>
          <p>已添加 {paired.display_name}，可以在手机端发起同步。</p>
          <button className="primary" onClick={() => setQR(undefined)}>
            完成
          </button>
        </Modal>
      ) : (
        qr && <Pair value={qr.image} close={() => setQR(undefined)} />
      )}
    </>
  );
}
