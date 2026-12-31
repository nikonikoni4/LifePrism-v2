import { useEffect, useState } from 'react';
import { ArrowRight, Check, Clock3, KeyRound, Link2, Smartphone } from 'lucide-react';
import type { Results } from '@bridge/settings';
import { Modal } from './parts';
import { RecoveryFields, type StorageRun } from './StorageMaintenance';

type Peer = Results['peers'][number];
type Grant = NonNullable<Results['s3']['pending_transfers']>[number];

function GrantInstructions({ grant, name, revoke }: { grant: Grant; name: string; revoke: () => void }) {
  const [now, tick] = useState(Date.now);
  useEffect(() => {
    const timer = setInterval(() => tick(Date.now()), 1000);
    return () => clearInterval(timer);
  }, []);
  const left = Math.max(0, Math.ceil((grant.expires_at_ms - now) / 1000));
  return (
    <div className="os-receipt">
      <div className="os-line">
        <h3>
          <Clock3 />
          {left ? '请在 ' + name + ' 上领取' : '领取时间已结束'}
        </h3>
        {left > 0 && (
          <strong>
            {Math.floor(left / 60)}:{String(left % 60).padStart(2, '0')}
          </strong>
        )}
      </div>
      <p>
        {grant.credentials ? '已授权领取访问密钥 ID 和访问密钥。' : '本次不含访问密钥。'}
        {grant.decryption ? (grant.write ? '同时授权解密历史和写入。' : '授权解密历史，手机保持只读。') : '未授予解密和写入权限。'}
      </p>
      {left > 0 && (
        <ol>
          <li>手机与电脑连接同一局域网，在两分钟内打开手机的「对象存储」。</li>
          <li>点击「从已配对电脑导入」，核对内容后领取。</li>
          <li>
            {grant.credentials
              ? '密钥保存在手机钥匙串，输入框会留空。'
              : '手机未保存访问密钥时，请手动填写。'}
            在「连接设置」中点「保存并检测连接」。
          </li>
        </ol>
      )}
      <div className="os-end">
        {left > 0 && <button onClick={revoke}>撤回未领取的授权</button>}
        {left === 0 && <small>正在刷新授权状态…</small>}
      </div>
    </div>
  );
}

export function StorageTransfer({
  peers,
  selected,
  selectPeer,
  status,
  run,
  busy,
  error,
  clearError,
  lanEnabled,
}: {
  peers: Peer[];
  selected: string;
  selectPeer: (id: string) => void;
  status: Results['s3'];
  run: StorageRun;
  busy: boolean;
  error: string;
  clearError: () => void;
  lanEnabled: boolean;
}) {
  const recipient = peers.find((p) => p.peer_id === selected);
  const [keys, setKeys] = useState<boolean>();
  const [permission, setPermission] = useState<'none' | 'readonly' | 'write'>('none');
  const [recovery, setRecovery] = useState('');
  const [password, setPassword] = useState('');
  const [confirm, setConfirm] = useState(false);
  const grant = status.pending_transfers?.find((p) => p.peer_id === selected);
  const canDecrypt = status.writable && !status.halt && status.freeze === 'none';
  const allow = permission !== 'none' && canDecrypt;
  const write = permission === 'write' && canDecrypt;
  const valid = recipient && keys !== undefined && (permission !== 'write' || recovery.trim()) && lanEnabled;
  function reset() {
    setKeys(undefined);
    setPermission('none');
    setRecovery('');
    setPassword('');
    setConfirm(false);
    clearError();
  }
  async function send() {
    if (!valid || !recipient || keys === undefined) return;
    const result = await run('lan-config-transfer', {
      peer_id: selected,
      credentials: keys,
      decryption: allow,
      write,
      ...(write ? { recovery_key: recovery.trim(), passphrase: password } : {}),
    });
    setConfirm(false);
    setRecovery('');
    setPassword('');
    if (result) reset();
  }
  async function revoke() {
    if (await run('revoke-transfer', { peer_id: selected })) reset();
  }
  return (
    <div className="os-phone">
      <div className="os-line">
        <div className="os-icon-title">
          <div className="os-icon">
            <Smartphone />
          </div>
          <div>
            <h3>发送到 iPhone</h3>
            <p>通过局域网传送配置，授权仅限领取一次。</p>
          </div>
        </div>
        {peers.length > 0 && (
          <select
            aria-label="接收设备"
            value={selected}
            onChange={(e) => {
              reset();
              selectPeer(e.target.value);
            }}
          >
            <option disabled value="">
              选择已配对设备
            </option>
            {peers.map((p) => (
              <option key={p.peer_id} value={p.peer_id}>
                {p.display_name}
              </option>
            ))}
          </select>
        )}
      </div>
      {!peers.length ? (
        <p>请先点击页面顶部的「扫码配对」添加 iPhone。</p>
      ) : grant && recipient ? (
        <GrantInstructions grant={grant} name={recipient.display_name} revoke={() => void revoke()} />
      ) : (
        <>
          {!lanEnabled && <p className="danger">请先开启下方的局域网同步服务。</p>}
          <div className="os-choices" role="group" aria-label="发送内容">
            {[true, false].map((include) => (
              <button
                key={String(include)}
                type="button"
                aria-pressed={keys === include}
                onClick={() => {
                  setKeys(include);
                  clearError();
                }}
              >
                {include ? <KeyRound /> : <Link2 />}
                <span>
                  <strong>{include ? '连接和访问密钥' : '仅连接信息'}</strong>
                  <small>{include ? '手机可直接检测，无需手填密钥' : '手机需已有密钥，或稍后手动填写'}</small>
                </span>
                <i>{keys === include && <Check />}</i>
              </button>
            ))}
          </div>
          {canDecrypt && (
            <div className="os-choices" role="group" aria-label="解密权限">
              <button
                type="button"
                aria-pressed={permission === 'readonly'}
                onClick={() => {
                  setPermission(permission === 'readonly' ? 'none' : 'readonly');
                  setRecovery('');
                  setPassword('');
                  clearError();
                }}
              >
                <Link2 />
                <span>
                  <strong>只读解密授权</strong>
                  <small>恢复密钥丢失时使用，手机可以查看和恢复历史</small>
                </span>
                <i>{permission === 'readonly' && <Check />}</i>
              </button>
              <button
                type="button"
                aria-pressed={permission === 'write'}
                onClick={() => {
                  setPermission(permission === 'write' ? 'none' : 'write');
                  setRecovery('');
                  setPassword('');
                  clearError();
                }}
              >
                <KeyRound />
                <span>
                  <strong>解密历史并允许写入</strong>
                  <small>需要原保险库恢复密钥 LP2-…</small>
                </span>
                <i>{permission === 'write' && <Check />}</i>
              </button>
            </div>
          )}
          {permission === 'write' && <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />}
          <div className="os-line os-phone-foot">
            <div className="os-hint">
              {status.probe_mode === 'compatible'
                ? 'iPhone 会独立检测。若手机显示只读，暂时无法双向同步。'
                : keys === undefined
                  ? '请选择要发送的内容。'
                  : keys
                    ? '将包含访问密钥 ID 和访问密钥。'
                    : '本次不含访问密钥。'}
            </div>
            <button className="primary" disabled={!valid} onClick={() => setConfirm(true)}>
              核对并发送
              <ArrowRight />
            </button>
          </div>
        </>
      )}
      {confirm && recipient && (
        <Modal
          title="确认授权"
          onClose={() => {
            if (!busy) setConfirm(false);
          }}
        >
          <p>仅允许「{recipient.display_name}」在两分钟内领取一次。</p>
          <div className="os-summary">
            <strong>{keys ? '包含访问密钥 ID 和访问密钥' : '仅发送连接信息，不含访问密钥'}</strong>
            <p>
              {keys ? '持有这些密钥的设备可以按存储商授予的权限访问存储桶。' : ''}
                {permission === 'write'
                  ? '手机还将获得解密全部历史和写入保险库的权限。'
                  : permission === 'readonly'
                    ? '手机将获得解密全部历史的权限，加入后保持只读。'
                    : '本次不授予解密历史或写入保险库的权限。'}
            </p>
          </div>
          <div className="os-end">
            <button disabled={busy} onClick={() => setConfirm(false)}>
              返回修改
            </button>
            <button className="primary" disabled={busy || !valid} onClick={() => void send()}>
              {busy ? '授权中…' : keys ? '确认发送配置和访问密钥' : '确认仅发送连接信息'}
            </button>
          </div>
        </Modal>
      )}
      {error && (
        <p className="danger" role="alert">
          {error}
        </p>
      )}
    </div>
  );
}
