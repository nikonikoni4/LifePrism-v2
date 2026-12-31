import { useState } from 'react';
import { ChevronRight, KeyRound, Unlink, RefreshCw, ShieldCheck } from 'lucide-react';
import type { Results } from '@bridge/settings';
import { RecoveryFields, type StorageRun } from './StorageMaintenance';
import { empty, keys, fields, validate } from './storageConnection';

export type StoragePage = 'keys' | 'lost' | 'server' | 'disconnect';
type Status = Results['s3'];
export function StorageOptions({ status, open }: { status: Status; open: (page: StoragePage) => void }) {
  return (
    <div className="os-options">
      {status.enabled && (
        <>
          <button className="plain" onClick={() => open('keys')}>
            <KeyRound />
            <span>恢复密钥</span>
            <small>{status.recovery_saved ? 'Windows Hello 已保护' : '未在本机保存'}</small>
            <ChevronRight />
          </button>
          {!status.recovery_saved && (
            <button className="plain" onClick={() => open('lost')}>
              <ShieldCheck />
              <span>丢失密钥，用本机数据重建</span>
              <ChevronRight />
            </button>
          )}
          <button className="plain" onClick={() => open('server')}>
            <RefreshCw />
            <span>更换服务器</span>
            <ChevronRight />
          </button>
        </>
      )}
      <button className="plain danger" onClick={() => open('disconnect')}>
        <Unlink />
        <span>解绑对象存储</span>
        <ChevronRight />
      </button>
    </div>
  );
}

export function StorageChange({
  page,
  status,
  run,
  open,
  done,
}: {
  page: StoragePage;
  status: Status;
  run: StorageRun;
  open: (page: StoragePage) => void;
  done: () => void;
}) {
  const [plan, setPlan] = useState<Status>();
  const [config, setConfig] = useState(empty);
  const [error, setError] = useState('');
  const [checked, setChecked] = useState(false);
  const [remove, setRemove] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [password, setPassword] = useState('');
  const [recovery, setRecovery] = useState('');
  const [manual, setManual] = useState(!status.recovery_saved);
  const [shown, setShown] = useState('');
  const [rotating, setRotating] = useState(false);
  const disconnect = page === 'disconnect';
  const replace = page === 'server';
  async function keyAction(rotate: boolean) {
    const r = await run(rotate ? 'rotate' : 'reveal', {
      confirmed: rotate,
      recovery_key: manual ? recovery.trim() : '',
      passphrase: password,
    });
    if (r?.recovery_key) {
      setShown(r.recovery_key);
      setPassword('');
      setRecovery('');
    }
  }
  if (page === 'keys') {
    if (shown)
      return (
        <div className="os-body os-key">
          <h3>{rotating ? '新的恢复密钥' : '当前恢复密钥'}</h3>
          <p>请另存到密码管理器。重装系统或更换电脑后，本机副本可能无法使用。</p>
          <code>{shown}</code>
          <div className="os-end">
            <button className="primary" onClick={done}>
              完成
            </button>
          </div>
        </div>
      );
    return (
      <div className="os-body">
        <h3>恢复密钥</h3>
        {manual ? (
          <>
            <p>输入原密钥并验证 Windows Hello，以后授权手机只需系统验证。</p>
            <RecoveryFields {...{ recovery, setRecovery, password, setPassword }} />
            <button className="plain sub" onClick={() => open('lost')}>
              密钥丢失，用本机数据重建
            </button>
          </>
        ) : (
          <>
            <p>已在这台电脑上加密保存。查看或重新生成时需要 Windows Hello。</p>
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
              <button onClick={() => setManual(true)}>使用手里的恢复密钥</button>
              <button onClick={() => open('lost')}>丢失密钥并重建</button>
            </details>
          </>
        )}
        {rotating ? (
          <>
            <p role="alert">
              原密钥将无法打开更新后的保险库。记录和已授权手机保持不变。请暂停其他电脑上的密钥操作。
            </p>
            <div className="os-end">
              <button onClick={() => setRotating(false)}>取消</button>
              <button className="primary" onClick={() => void keyAction(true)}>
                验证并生成新密钥
              </button>
            </div>
          </>
        ) : (
          <div className="os-end">
            <button disabled={manual && !recovery.trim()} onClick={() => void keyAction(false)}>
              {manual ? '验证并保存到本机' : '查看恢复密钥'}
            </button>
            <button
              disabled={manual && !recovery.trim()}
              className="primary"
              onClick={() => setRotating(true)}
            >
              重新生成恢复密钥
            </button>
          </div>
        )}
      </div>
    );
  }
  async function prepare() {
    if (replace) {
      const value = { ...config };
      for (const key of keys) value[key] = value[key].trim();
      const invalid = validate(value);
      if (invalid) {
        setError(invalid[1]);
        return;
      }
      setConfig(value);
    }
    setError('');
    const result = await run('prepare-change', { write: !disconnect });
    if (result?.change_id) setPlan(result);
  }
  async function apply() {
    if (!plan?.change_id || !checked) return;
    if (remove && !confirmDelete) {
      setConfirmDelete(true);
      return;
    }
    const result = await run(disconnect ? 'disconnect' : 'rebuild', {
      ...(replace ? config : {}),
      change_id: plan.change_id,
      confirmed: true,
      ...(disconnect ? {} : { recovery_key: plan.recovery_key ?? '' }),
      ...(remove ? { delete_previous: true, delete_confirmation: plan.change_id } : {}),
    });
    if (result) done();
  }
  if (confirmDelete)
    return (
      <div className="os-body">
        <h3>确认删除旧云端数据？</h3>
        <p className="danger">
          将从 {status.location?.bucket}/{status.location?.prefix}{' '}
          删除已核实属于旧库的文件。其他设备会失去这份云端副本，此操作无法撤销。
        </p>
        <div className="os-end">
          <button
            onClick={() => {
              setConfirmDelete(false);
              setRemove(false);
            }}
          >
            取消删除
          </button>
          <button className="danger" onClick={() => void apply()}>
            确认删除并{disconnect ? '解绑' : '更换'}
          </button>
        </div>
      </div>
    );
  return (
    <div className="os-body">
      <h3>{disconnect ? '解绑对象存储' : replace ? '更换服务器' : '用本机数据重建'}</h3>
      <p>
        {disconnect
          ? '解绑后返回首次配置。本机记录、附件和手机配对都会保留。'
          : '在' +
            (replace ? '新服务器' : '当前存储桶') +
            '的独立目录建库，备份本机数据，上传并核验后再切换。完成后需要重新授权手机。'}
      </p>
      {!plan ? (
        <>
          {replace && (
            <div className="os-fields os-config">
              {keys.map((k) => (
                <label key={k} className="field">
                  <span>
                    {fields[k]} <small>{k === 'prefix' ? '可选' : '必填'}</small>
                  </span>
                  <input
                    aria-label={fields[k]}
                    autoComplete="off"
                    type={k.endsWith('key') ? 'password' : 'text'}
                    value={config[k]}
                    onChange={(e) => setConfig({ ...config, [k]: e.target.value })}
                  />
                </label>
              ))}
            </div>
          )}
          {error && (
            <p role="alert" className="danger">
              {error}
            </p>
          )}
          <div className="os-end">
            <button className="primary" onClick={() => void prepare()}>
              检查本机数据
            </button>
          </div>
        </>
      ) : (
        <>
          <p>本机还有 {plan.pending} 项未上传。请先确认其他设备的更改已同步到本机。</p>
          {plan.devices?.map((d) => (
            <p key={d.name}>
              {d.name} ·{' '}
              {d.checked_at ? '上次确认 ' + new Date(d.checked_at).toLocaleString() : '尚未收到同步记录'}
            </p>
          ))}
          {!disconnect && (
            <div className="os-key">
              <h3>新恢复密钥</h3>
              <code>{plan.recovery_key}</code>
            </div>
          )}
          <label className="os-consent">
            <input type="checkbox" checked={checked} onChange={(e) => setChecked(e.target.checked)} />
            我已确认本机记录完整{disconnect ? '' : '，并另存了新密钥'}
          </label>
          {page !== 'lost' && status.enabled && (
            <label className="os-consent">
              <input type="checkbox" checked={remove} onChange={(e) => setRemove(e.target.checked)} />
              同时删除旧服务器上的 LifePrism 数据
            </label>
          )}
          {!remove && <p>保留旧云端数据。其他设备仍可访问旧库。</p>}
          <div className="os-end">
            <button
              onClick={() => {
                setPlan(undefined);
                setChecked(false);
                setRemove(false);
              }}
            >
              重新检查
            </button>
            <button
              className={disconnect ? 'danger' : 'primary'}
              disabled={!checked}
              onClick={() => void apply()}
            >
              {remove ? '继续确认删除' : disconnect ? '验证并解绑' : '验证并开始迁移'}
            </button>
          </div>
        </>
      )}
    </div>
  );
}
