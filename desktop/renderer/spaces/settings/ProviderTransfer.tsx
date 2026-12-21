import { useEffect, useState } from 'react';
import type { Provider, Results } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Brand } from './Providers';
import { Load, Modal, Switch, message, useSettings } from './parts';

type Status = Results['authorizeProviders'];
const states: Record<Status['state'], string> = {
  pending: '等待 iPhone 确认',
  imported: '已导入到 iPhone',
  claimed: 'iPhone 已领取，尚未收到保存回执',
  revoked: '已撤回授权',
  declined: 'iPhone 已拒绝',
  expired: '本次授权已过期',
  failed: '传输失败，请重新授权',
  changed: '模型配置已更新，请重新选择',
};

function unavailable(p: Provider) {
  if (!p.models.length) return '暂无模型';
  try {
    const url = new URL(p.base_url);
    if (url.protocol !== 'https:' || !url.hostname.includes('.') ||
        /(\.\d+|\.local|\.home|\.internal|\.lan|\.localhost|\.home\.arpa|\])$/i.test(url.hostname)) {
      return '仅本机';
    }
    return '';
  } catch {
    return '地址无效';
  }
}

export function ProviderTransfer({ peer, close }: {
  peer: Results['peers'][number];
  close: () => void;
}) {
  const models = useSettings('models');
  const [ids, select] = useState<string[]>([]);
  const [includeKeys, include] = useState(false);
  const [status, show] = useState<Status | null>();
  const [busy, wait] = useState(false);
  const [error, report] = useState('');
  const data = models.data;
  const peerId = peer.peer_id;
  const state = status?.state;
  const initial = status === undefined;
  const canInclude = !!data?.secured.some(id => ids.includes(id));

  useEffect(() => {
    if (busy || state && state !== 'pending' && state !== 'claimed') return;
    let live = true;
    let timer: ReturnType<typeof setTimeout>;
    async function refresh() {
      try {
        const latest = await requestSettings({ kind: 'transferStatus', peer: peerId });
        if (!live) return;
        show(latest);
        report('');
        if (latest?.state === 'pending' || latest?.state === 'claimed') {
          timer = setTimeout(() => void refresh(), latest.state === 'pending' ? 1000 : 3000);
        }
      } catch (e) {
        if (!live) return;
        report(message(e));
        timer = setTimeout(() => void refresh(), 3000);
      }
    }
    if (initial || state) void refresh();
    return () => { live = false; clearTimeout(timer); };
  }, [busy, peerId, state, initial]);

  async function submit() {
    if (!data || busy) return;
    wait(true);
    report('');
    try {
      if (status?.state === 'pending') {
        show(await requestSettings({ kind: 'revokeTransfer',
          data: { peer_id: peerId, grant_id: status.grant_id } }));
      } else if (!status && ids.length) {
        show(await requestSettings({ kind: 'authorizeProviders', data: {
          peer_id: peerId, provider_ids: ids, include_keys: includeKeys && canInclude,
          revision: data.revision, instance_id: data.instance_id,
        } }));
      }
    } catch (e) {
      report(message(e));
      select([]);
      include(false);
      void models.refetch();
    } finally {
      wait(false);
    }
  }

  return (
    <Modal title="发送模型配置" onClose={() => { if (!busy) close(); }}>
      <p>接收设备 · <strong>{peer.display_name}</strong> · {peer.peer_instance_id}</p>
      {error && <p role="alert" className="danger">{error}</p>}
      {status === undefined || !data ? <Load error={models.error} /> : status ? (
        <>
          <h3 role="status">{states[status.state]}</h3>
          {state === 'pending' ? (
            <>
              <p>请在手机「设置 → 配对与同步」查看待导入配置，剩余 {status.remaining_seconds} 秒。关闭窗口后授权仍然有效。</p>
              <button disabled={busy} onClick={() => void submit()}>撤回授权</button>
            </>
          ) : (
            <>
              <p>{state === 'claimed' ? '请先在手机上检查保存结果。已领取的授权无法撤回。' : '两端独立保存，后续修改不会自动传输。'}</p>
              <button onClick={() => { show(null); select([]); include(false); void models.refetch(); }}>再次发送</button>
            </>
          )}
        </>
      ) : (
        <>
          {!data.config.providers.length && <p>请先在「模型服务」中添加在线模型。</p>}
          {data.config.providers.map(p => {
            const reason = unavailable(p);
            const checked = ids.includes(p.id);
            return (
              <button key={p.id} className="transfer-choice" role="checkbox" aria-checked={checked}
                disabled={busy || !!reason} onClick={() => {
                  select(checked ? ids.filter(id => id !== p.id) : [...ids, p.id]);
                  include(false);
                }}>
                <Brand name={p.name} />
                <span><strong>{p.name}</strong><small>{p.base_url}</small></span>
                <small>{reason || p.models.length + ' 个模型'}</small>
                <span aria-hidden="true">{checked ? '✓' : '○'}</span>
              </button>
            );
          })}
          <div className="row">
            <h3>包含所选服务商的 API Key</h3>
            <Switch label="包含所选服务商的 API Key" value={includeKeys && canInclude}
              disabled={busy || !canInclude} onChange={include} />
          </div>
          <p>{includeKeys && canInclude
            ? '仅本次传输所选服务商已保存的密钥。解除配对不会撤销已导入的密钥。'
            : '仅发送服务地址、协议和模型列表。手机可以另行填写密钥。'}</p>
          <div className="flex end">
            <button disabled={busy} onClick={close}>暂时跳过</button>
            <button disabled={busy || !ids.length || models.isFetching || !!models.error}
              className="primary" onClick={() => void submit()}>
              {includeKeys && canInclude ? '授权发送配置与密钥' : '发送配置'}
            </button>
          </div>
        </>
      )}
    </Modal>
  );
}
