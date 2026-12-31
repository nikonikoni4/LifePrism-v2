import { useImperativeHandle, useRef, useState, type Ref } from 'react';
import {
  ArrowRight,
  Check,
  ChevronDown,
  Cloud,
  CloudCheck,
  Info,
  LockKeyhole,
  RefreshCw,
  Settings2,
  ShieldCheck,
} from 'lucide-react';
import type { Results, SettingsCommand } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Switch, message } from './parts';
import { empty, fields, keys, probeMessage, storageErrors, validate, type Field } from './storageConnection';
import { RecoveryFields, StorageMaintenance, type StorageRun } from './StorageMaintenance';
import { StorageTransfer } from './StorageTransfer';
import './objectStorage.css';

type Command = Extract<SettingsCommand, { kind: 's3' }>;
type Status = Results['s3'];
type Area = 'connection' | 'vault' | 'daily' | 'phone' | 'tools';

function Connection({
  status,
  run,
  close,
  editing,
}: {
  status: Status;
  run: StorageRun;
  close: () => void;
  editing: boolean;
}) {
  const [config, setConfig] = useState({ ...empty, ...status.location });
  const [issue, setIssue] = useState<[Field, string]>();
  const placeholders = {
    endpoint: 'https://s3.cn-east-1.qiniucs.com',
    region: 'cn-east-1',
    bucket: '存储桶名称',
    prefix: '例如 repo，留空使用根目录',
    access_key: 'AccessKey',
    secret_key: 'SecretKey',
  };
  const saved = { ...empty, ...status.location };
  const unchanged = !!status.location && keys.every((k) => config[k] === saved[k]);
  async function save() {
    if (!unchanged) {
      const value = { ...config };
      for (const key of keys) value[key] = value[key].trim();
      const invalid = validate(value);
      setIssue(invalid);
      if (invalid) return;
      if (!(await run('config', value))) return;
      setConfig({ ...value, access_key: '', secret_key: '' });
    }
    const result = await run('probe');
    if (result && result.probe_mode !== 'blocked') close();
  }
  return (
    <div className="os-body">
      <h3>{editing ? '管理存储连接' : '连接你的存储桶'}</h3>
      <p>
        {status.location
          ? '密钥已保存。直接检测无需重填，修改连接时请同时填写两项密钥。'
          : '填写存储商提供的 S3 信息。记录和附件会在本机加密后上传。'}
      </p>
      <div className="os-fields os-config">
        {keys.map((k) => (
          <label key={k} className="field">
            <span>
              {fields[k]}{' '}
              <small>{k === 'prefix' ? '可选' : unchanged && k.endsWith('key') ? '已保存' : '必填'}</small>
            </span>
            <input
              aria-label={fields[k]}
              aria-invalid={issue?.[0] === k}
              required={k !== 'prefix' && !(unchanged && k.endsWith('key'))}
              type={k.endsWith('key') ? 'password' : 'text'}
              autoComplete="off"
              value={config[k]}
              placeholder={status.location && k.endsWith('key') ? '已保存 · 重新填写可替换' : placeholders[k]}
              onChange={(e) => {
                setConfig({ ...config, [k]: e.target.value });
                setIssue(undefined);
              }}
            />
            {issue?.[0] === k ? (
              <small role="alert" className="danger">
                {issue[1]}
              </small>
            ) : k === 'region' ? (
              <small>填写区域代码，例如 cn-east-1。</small>
            ) : null}
          </label>
        ))}
      </div>
      <div className="os-end">
        {editing && <button onClick={close}>取消</button>}
        {!status.location && (status.probe_mode !== 'untested' || status.state === 'READY') && (
          <button onClick={() => void run('probe')}>检测已保存的连接</button>
        )}
        <button className="primary" onClick={() => void save()}>
          {unchanged ? '重新检测存储桶' : '保存并检测连接'}
          <ArrowRight />
        </button>
      </div>
    </div>
  );
}

function Vault({
  status,
  run,
  issued,
  cancel,
}: {
  status: Status;
  run: StorageRun;
  issued: string;
  cancel: () => void;
}) {
  const [join, setJoin] = useState(false);
  const [recovery, setRecovery] = useState('');
  const [password, setPassword] = useState('');
  const resume = status.state !== 'UNCONFIGURED';
  async function finish() {
    const result = await run(join ? 'join' : 'init', {
      recovery_key: issued || recovery.trim(),
      passphrase: password,
    });
    if (result) {
      setRecovery('');
      setPassword('');
    }
  }
  if (issued)
    return (
      <div className="os-body os-key">
        <h3>
          <LockKeyhole />
          先保存你的恢复密钥
        </h3>
        <p>这串密钥只显示一次。请复制到密码管理器或离线保存，换设备或恢复记录时需要它。</p>
        <code>{issued}</code>
        <div className="os-end">
          <button
            onClick={() => {
              cancel();
              setPassword('');
            }}
          >
            取消建库
          </button>
          <button className="primary" onClick={() => void finish()}>
            已保存密钥，创建保险库
          </button>
        </div>
      </div>
    );
  return (
    <div className="os-body">
      <h3>{resume ? '继续创建保险库' : join ? '加入已有保险库' : '创建加密保险库'}</h3>
      <p>
        {resume
          ? '上次建库未完成。请使用当时保存的恢复密钥继续。'
          : join
            ? '输入原来的恢复密钥。本机会以只读方式加入，不上传本机更改。'
            : '保险库用来存放加密的记录和附件。首次使用请选择空目录，已有保险库请直接加入。'}
      </p>
      {join || resume ? (
        <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />
      ) : (
        <details className="os-extra">
          <summary>
            设置附加口令（可选）
            <ChevronDown />
          </summary>
          <label className="field">
            附加口令
            <input
              type="password"
              autoComplete="off"
              value={password}
              onChange={(e) => setPassword(e.target.value)}
            />
            <small>设置后，恢复时必须同时提供恢复密钥和附加口令。</small>
          </label>
        </details>
      )}
      <div className="os-end">
        {!resume && (
          <button
            onClick={() => {
              setJoin(!join);
              setRecovery('');
              setPassword('');
            }}
          >
            {join ? '返回新建' : '已有保险库，只读加入'}
          </button>
        )}
        {join || resume ? (
          <button className="primary" disabled={!recovery.trim()} onClick={() => void finish()}>
            {resume ? '继续建库' : '只读加入'}
          </button>
        ) : (
          <button className="primary" onClick={() => void run('recovery-key')}>
            生成恢复密钥
            <ArrowRight />
          </button>
        )}
      </div>
    </div>
  );
}

function ProbeNotice({ status }: { status: Status }) {
  if (status.probe_mode === 'blocked')
    return (
      <div className="os-warning danger" role="alert">
        {probeMessage(status)}
      </div>
    );
  if (status.probe_mode !== 'compatible' || !status.writable) return null;
  const risk = status.probe_issues?.some((x) => ['create', 'race', 'update', 'multipart'].includes(x));
  return (
    <details className="os-warning">
      <summary>
        <Info />
        {risk ? '可正常读写，同时修改同一文件可能丢失更改' : '存储桶可读写，部分附件传输功能受限'}
        <ChevronDown />
      </summary>
      <p>{probeMessage(status)}</p>
    </details>
  );
}

function Daily({ status, run }: { status: Status; run: StorageRun }) {
  const recovering = status.restore !== 'none' && status.restore !== 'idle';
  const problem = status.halt
    ? '同步已暂停，请先检查同步分歧。'
    : status.freeze !== 'none'
      ? '正在交接，已暂停上传。'
      : recovering
        ? '正在从云端恢复数据。'
        : status.paused
          ? '自动同步已暂停，请检查连接后手动重试。'
          : status.probe_mode === 'untested'
            ? '需要先检测存储桶。'
            : !status.writable && status.probe_mode !== 'blocked'
              ? '本机处于只读恢复状态，不能发布更改。'
              : '';
  return (
    <div className="os-daily os-line">
      <div>
        <h3>{problem || (status.pending ? '有 ' + status.pending + ' 条更改待上传' : '暂无待上传的更改')}</h3>
        <p>
          {status.backup === 'backup_complete' ? '云端备份已验证' : '云端备份尚未完整验证'}
          {status.missing || status.corrupt
            ? ' · 缺失 ' + status.missing + ' 项，损坏 ' + status.corrupt + ' 项'
            : ''}
        </p>
      </div>
      <div className="os-actions">
        {status.writable && (
          <>
            <span>自动同步</span>
            <Switch label="自动同步" value={status.auto} onChange={(auto) => void run('auto', { auto })} />
          </>
        )}
        {status.probe_mode === 'blocked' || status.probe_mode === 'untested' ? (
          <button onClick={() => void run('probe')}>
            <RefreshCw />
            重新检测存储桶
          </button>
        ) : (
          <button disabled={!!status.halt || recovering} onClick={() => void run('sync')}>
            <RefreshCw />
            {status.writable ? '立即同步' : '仅拉取更新'}
          </button>
        )}
      </div>
    </div>
  );
}

export function ObjectStorage({
  status,
  peers,
  refresh,
  openTransferRef,
  storageError,
  lanEnabled = true,
}: {
  status: Status | undefined;
  peers: Results['peers'];
  refresh: () => Promise<unknown>;
  openTransferRef?: Ref<(id: string) => void>;
  storageError?: unknown;
  lanEnabled?: boolean;
}) {
  const [editing, setEditing] = useState(false);
  const [issued, setIssued] = useState('');
  const [busy, setBusy] = useState<Command['action']>();
  const [feedback, setFeedback] = useState<{ area: Area; error?: string; success?: string }>();
  const [peer, setPeer] = useState('');
  const panel = useRef<HTMLElement>(null);
  const phone = useRef<HTMLDivElement>(null);
  const selected = peer || (peers.length === 1 ? (peers[0]?.peer_id ?? '') : '');
  const clear = () => setFeedback(undefined);
  useImperativeHandle(openTransferRef, () => (id) => {
    if (busy || issued) return;
    setPeer(id);
    setEditing(false);
    clear();
    requestAnimationFrame(() => {
      const target = phone.current ?? panel.current;
      target?.focus({ preventScroll: true });
      target?.scrollIntoView?.({ block: 'center' });
    });
  });

  function runner(area: Area): StorageRun {
    return async (action, data = {}) => {
      if (busy) return;
      setBusy(action);
      clear();
      try {
        const result = await requestSettings({ kind: 's3', action, data });
        if (action === 'recovery-key') {
          if (!result.recovery_key) throw new Error('未能生成恢复密钥，请重试。');
          setIssued(result.recovery_key);
          return result;
        }
        if (action === 'init') setIssued('');
        let success = '';
        switch (action) {
          case 'config':
            break;
          case 'probe':
            if (result.probe_mode === 'protected') success = '检测通过，存储桶支持安全写入。';
            break;
          case 'lan-config-transfer':
            if (!result.pending_transfers)
              success = data.credentials
                ? '已授权领取连接和访问密钥，请在两分钟内用手机导入。'
                : '已授权领取连接信息，不含访问密钥。请在两分钟内用手机导入。';
            break;
          case 'revoke-transfer':
            success = '已撤回未领取的授权。';
            break;
          case 'sync':
            success = result.writable ? '同步完成。' : '已拉取远端数据，未发布本机更改。';
            break;
          case 'auto':
            success = result.auto ? '已开启自动同步。' : '已关闭自动同步。';
            break;
          case 'init':
            success = '保险库已创建，可以开始同步。';
            break;
          case 'join':
            success = '已以只读方式加入保险库。';
            break;
          case 'restore-backup':
            success = '已恢复到独立目录，当前数据未变更。';
            break;
          default:
            success = '操作完成。';
        }
        if (success) setFeedback({ area, success });
        await refresh();
        return result;
      } catch (e) {
        const reason = message(e);
        const code = Object.keys(storageErrors).find((k) => reason.includes(k));
        setFeedback({ area, error: (code && storageErrors[code]) || reason });
      } finally {
        setBusy(undefined);
      }
    };
  }

  if (!status)
    return (
      <section className="panel inset os-panel">
        <h2>
          <Cloud />
          对象存储
        </h2>
        {storageError ? (
          <p role="alert">
            暂时无法读取对象存储设置。<button onClick={() => void refresh()}>重试</button>
          </p>
        ) : (
          <p>正在读取连接状态…</p>
        )}
      </section>
    );
  const ready = status.enabled;
  const step = ready
    ? 3
    : status.state === 'READY'
      ? 1
      : issued || status.state !== 'UNCONFIGURED' || status.writable
        ? 2
        : 1;
  const location = status.location;
  const badge = editing
    ? '连接设置'
    : status.probe_mode === 'blocked' || (!ready && status.state === 'READY')
      ? '连接异常'
      : ready
        ? status.halt || status.paused || status.freeze !== 'none'
          ? '已暂停'
          : status.probe_mode === 'untested'
            ? '待检测'
            : status.writable
              ? '已启用'
              : '只读'
        : step === 2
          ? '待完成建库'
          : location
            ? '待检测'
            : '未连接';
  const error = feedback?.error ?? '';
  return (
    <section className="panel inset os-panel" ref={panel} tabIndex={-1} aria-label="对象存储">
      <div className="os-line os-heading">
        <div className="os-icon-title">
          <div className="os-icon">{ready ? <CloudCheck /> : <Cloud />}</div>
          <div>
            <h2>
              对象存储{' '}
              <small data-tone={badge === '已启用' ? 'ok' : badge === '连接异常' ? 'bad' : 'idle'}>
                {badge}
              </small>
            </h2>
            {location && (
              <p>
                {location.bucket}
                {location.prefix ? '/' + location.prefix : ''} · {location.region}
              </p>
            )}
          </div>
        </div>
        {!editing && !issued && step > 1 && (
          <button
            className="plain sub"
            disabled={!!busy}
            onClick={() => {
              clear();
              setEditing(true);
            }}
          >
            <Settings2 />
            连接设置
          </button>
        )}
      </div>
      <fieldset disabled={!!busy} aria-busy={!!busy}>
        {!ready && !editing && (
          <ol className="os-steps" aria-label="设置进度">
            {['连接存储桶', '设置保险库', '同步与授权'].map((label, i) => (
              <li key={label} aria-current={i + 1 === step ? 'step' : undefined} data-done={i + 1 < step}>
                <i>{i + 1 < step ? <Check /> : i + 1}</i>
                {label}
              </li>
            ))}
          </ol>
        )}
        {!issued && <ProbeNotice status={status} />}
        {editing || step === 1 ? (
          <Connection
            status={status}
            editing={editing}
            run={runner('connection')}
            close={() => setEditing(false)}
          />
        ) : !ready ? (
          <Vault
            status={status}
            issued={issued}
            cancel={() => {
              setIssued('');
              clear();
            }}
            run={runner('vault')}
          />
        ) : (
          <Daily status={status} run={runner('daily')} />
        )}
        {feedback?.area !== 'phone' && feedback?.area !== 'tools' && error && (
          <p role="alert" className="danger">
            {error}
          </p>
        )}
        {feedback?.success && (
          <p role="status" className="os-success">
            <ShieldCheck />
            {feedback.success}
          </p>
        )}
        {busy && (
          <p role="status" className="small">
            {busy === 'probe' ? '正在检测存储桶的读写能力…' : '正在处理，请稍候…'}
          </p>
        )}
        {!editing && ready && (
          <div ref={phone} tabIndex={-1}>
            <StorageTransfer
              key={selected}
              peers={peers}
              selected={selected}
              selectPeer={setPeer}
              status={status}
              lanEnabled={lanEnabled}
              run={runner('phone')}
              busy={!!busy}
              error={feedback?.area === 'phone' ? error : ''}
              clearError={() => {
                if (feedback?.error) clear();
              }}
            />
          </div>
        )}
        {!editing && !issued && step > 1 && (
          <StorageMaintenance
            status={status}
            busy={!!busy}
            run={runner('tools')}
            error={feedback?.area === 'tools' ? error : ''}
            clearError={() => {
              if (feedback?.error) clear();
            }}
          />
        )}
      </fieldset>
    </section>
  );
}
