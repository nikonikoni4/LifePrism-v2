import { useState } from 'react';
import {
  ArrowLeft,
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
import { message } from './parts';
import { requestSettings } from '@renderer/platform/settingsAdapter';

import { empty, fields, keys, probeMessage, storageMessage, validate, type Field } from './storageConnection';
import { RecoveryFields, StorageMaintenance, type StorageRun } from './StorageMaintenance';

import { StorageChange, StorageOptions, type StoragePage } from './StorageChange';
import './objectStorage.css';

type Command = Extract<SettingsCommand, { kind: 's3' }>;
type Status = Results['s3'];
type Area = 'connection' | 'vault' | 'tools';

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
        <p>请另存一份。本机将加密保存副本，之后授权手机只需通过 Windows Hello 验证。</p>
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
      {(join || resume) && <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />}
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

export function ProbeNotice({ status }: { status: Status }) {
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

export function cloudProblem(status: Status) {
  const recovering = status.restore !== 'none' && status.restore !== 'idle';
  return status.halt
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
}
export function ObjectStorage({
  status,
  refresh,
  storageError,
  onBack,
  initialPage,
}: {
  initialPage?: StoragePage;
  onBack?: () => void;
  status: Status | undefined;
  refresh: () => Promise<unknown>;
  storageError?: unknown;
}) {
  const [page, setPage] = useState<StoragePage | undefined>(initialPage);
  const [editing, setEditing] = useState(false);
  const [issued, setIssued] = useState('');
  const [busy, setBusy] = useState<Command['action']>();
  const [feedback, setFeedback] = useState<{ area: Area; error?: string; success?: string }>();
  const clear = () => setFeedback(undefined);
  function runner(area: Area): StorageRun {
    return async (action, data = {}, onInvalidPlan) => {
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
          case 'prepare-change':
          case 'reveal':
          case 'rotate':
            break;
          case 'rebuild':
            success = '新库已验证并启用。' +
              (result.pending ? (result.auto ? '新增记录将自动补传。' : '新增记录待上传，请点击「立即同步」。') : '') +
              '请返回「我的手机」重新授权。';
            break;
          case 'disconnect':
            success = '已解绑。你的本机记录、附件和手机配对已保留。';
            break;
          case 'config':
            break;
          case 'probe':
            if (result.probe_mode === 'protected') success = '检测通过，存储桶支持安全写入。';
            break;
          case 'init':
            success = '保险库已创建，可以开始同步。';
            break;
          case 'join':
            success = '已以只读方式加入保险库。';
            break;
          default:
            success = '操作完成。';
        }
        if (success) setFeedback({ area, success });
        await refresh();
        return result;
      } catch (e) {
        const reason = message(e);
        if (reason.includes('S3_CHANGE_CLEANUP')) setPage(undefined);
        if (/S3_CHANGE_(EXPIRED|STALE|EDITED|COPY_CHANGED)|S3_BINDING_CHANGED/.test(reason)) onInvalidPlan?.();
        setFeedback({ area, error: storageMessage(e) });
        await refresh().catch(() => undefined);
      } finally {
        setBusy(undefined);
      }
    };
  }

  const back = onBack && (
    <div className="ds-back">
      <button
        className="plain sub"
        disabled={!!busy}
        onClick={() => {
          if (page) {
            setPage(undefined);
            clear();
          } else if (editing) {
            setEditing(false);
            clear();
          } else if (issued) {
            setIssued('');
            clear();
          } else onBack();
        }}
      >
        <ArrowLeft />
        返回
      </button>
    </div>
  );
  if (!status)
    return (
      <>
        {back}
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
      </>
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
    <>
      {back}
      <section className="panel inset os-panel" tabIndex={-1} aria-label="对象存储">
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
          {!page && !editing && !issued && step > 1 && (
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
          {!page && !ready && !editing && (
            <ol className="os-steps" aria-label="设置进度">
              {['连接存储桶', '设置保险库', '同步与授权'].map((label, i) => (
                <li key={label} aria-current={i + 1 === step ? 'step' : undefined} data-done={i + 1 < step}>
                  <i>{i + 1 < step ? <Check /> : i + 1}</i>
                  {label}
                </li>
              ))}
            </ol>
          )}
          {!page && !issued && <ProbeNotice status={status} />}
          {page ? (
            <StorageChange
              key={page}
              page={page}
              status={status}
              run={runner('connection')}
              open={(p) => {
                clear();
                setPage(p);
              }}
              done={() => setPage(undefined)}
            />
          ) : editing || step === 1 ? (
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
            <div className="os-daily os-line">
              {cloudProblem(status) && <p>{cloudProblem(status)}</p>}
              {!!(status.missing || status.corrupt) && (
                <p role="alert">
                  云端缺失 {status.missing} 项，损坏 {status.corrupt} 项。
                </p>
              )}
              <button onClick={() => void runner('connection')('probe')}>
                <RefreshCw />
                重新检测存储桶
              </button>
            </div>
          )}
          {!editing && !page && !issued && (ready || !!location || status.state !== 'UNCONFIGURED') && (
            <StorageOptions
              status={status}
              open={(p) => {
                clear();
                setPage(p);
              }}
            />
          )}
          {feedback?.area !== 'tools' && error && (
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
              {busy === 'rebuild'
                ? '请完成 Windows Hello 验证。正在备份、上传并核验，请勿关闭应用。'
                : busy === 'probe'
                  ? '正在检测存储桶的读写能力…'
                  : '正在处理，请稍候…'}
            </p>
          )}
          {!page && !editing && !issued && step > 1 && (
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
    </>
  );
}
