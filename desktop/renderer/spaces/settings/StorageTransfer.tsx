import { useEffect, useState } from 'react';
import type { Results } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Modal } from './parts';
import { RecoveryFields } from './StorageMaintenance';
import { storageMessage } from './storageConnection';

export function StorageTransfer({
  peer,
  status,
  refresh,
  enabled,
  openLan,
  openRecovery,
  close,
}: {
  peer: Results['peers'][number];
  status: Results['s3'];
  refresh: () => Promise<unknown>;
  enabled: boolean;
  openLan: () => void;
  openRecovery: () => void;
  close: () => void;
}) {
  const [recovery, setRecovery] = useState('');
  const [password, setPassword] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const grant = status.pending_transfers?.find((g) => g.peer_id === peer.peer_id);
  const [sent, setSent] = useState(!!grant);
  const [revoked, setRevoked] = useState(false);
  const [now, tick] = useState(Date.now);
  const left = grant ? Math.max(0, Math.ceil((grant.expires_at_ms - now) / 1000)) : 0;
  useEffect(() => {
    if (!grant) return;
    const timer = setInterval(() => tick(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [grant]);
  async function submit(revoke: boolean) {
    setBusy(true);
    setError('');
    try {
      await requestSettings({
        kind: 's3',
        action: revoke ? 'revoke-transfer' : 'lan-config-transfer',
        data: revoke
          ? { peer_id: peer.peer_id }
          : {
              peer_id: peer.peer_id,
              credentials: true,
              decryption: true,
              write: true,
              recovery_key: recovery.trim(),
              passphrase: password,
            },
      });
      setSent(true);
      setRevoked(revoke);
      await refresh();
    } catch (e) {
      setError(storageMessage(e));
    } finally {
      setRecovery('');
      setPassword('');
      setBusy(false);
    }
  }
  const authorized = status.authorized_devices?.includes(peer.peer_instance_id);
  return (
    <Modal
      title={'授权云端同步 · ' + peer.display_name}
      onClose={() => {
        if (!busy) close();
      }}
    >
      {!enabled ? (
        <>
          <p>授权需要通过局域网传递，请先开启局域网服务。</p>
          <button className="primary" onClick={openLan}>
            前往局域网设置
          </button>
        </>
      ) : grant ? (
        <>
          <p role="status">{left ? '等待手机领取，剩余 ' + left + ' 秒' : '领取时间已结束，正在刷新状态…'}</p>
          <p>
            手机与电脑连接同一 Wi-Fi，打开
            LifePrism，点击「接受并连接」。没看到弹窗时，可在同步设置中点击「从已配对电脑导入」。
          </p>
          <button disabled={busy || !left} onClick={() => void submit(true)}>
            撤回未领取的授权
          </button>
        </>
      ) : sent ? (
        <>
          <p role="status">
            {revoked
              ? '已撤回未领取的授权。'
              : authorized
                ? '已登记手机写入权限，请在手机上确认接入状态。'
                : '邀请已结束，请在手机上确认是否已领取。'}
          </p>
          <button onClick={close}>完成</button>
        </>
      ) : (
        <>
          <p>将通过局域网发送存储连接和访问密钥，允许这台手机读取全部历史并上传修改。</p>
          {status.recovery_saved ? (
            <>
              <p>请使用 Windows Hello 验证。</p>
              <details className="os-extra">
                <summary>旧库解锁选项</summary>
                <label className="field">
                  附加口令（设置过才需要）
                  <input
                    type="password"
                    autoComplete="off"
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                  />
                </label>
              </details>
            </>
          ) : (
            <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />
          )}
          <button className="plain sub" onClick={openRecovery} disabled={busy}>
            {status.recovery_saved ? '管理恢复密钥' : '密钥丢失，用本机数据重建'}
          </button>
          <div className="os-end">
            <button disabled={busy} onClick={close}>
              取消
            </button>
            <button
              className="primary"
              disabled={busy || (!status.recovery_saved && !recovery.trim())}
              onClick={() => void submit(false)}
            >
              {busy ? '正在授权…' : '确认授权'}
            </button>
          </div>
        </>
      )}
      {error && (
        <p role="alert" className="danger">
          {error}
        </p>
      )}
    </Modal>
  );
}
