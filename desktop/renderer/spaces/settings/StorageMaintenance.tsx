import { useState } from 'react';
import type { Results, SettingsCommand } from '@bridge/settings';
import { ChevronDown, ChevronRight } from 'lucide-react';
import { Modal } from './parts';

type Command = Extract<SettingsCommand, { kind: 's3' }>;
export type StorageRun = (
  action: Command['action'],
  data?: Command['data'],
) => Promise<Results['s3'] | undefined>;

const tasks = {
  'pre-merge-backup': ['创建本地备份', '在这台电脑保存一份当前数据。请记下生成的备份编号。'],
  'restore-backup': ['从本地备份恢复', '将备份恢复到独立目录，当前数据保持不变。'],
  'backup-verify': ['验证云端备份', '检查云端记录和附件是否完整，可能需要一些时间。'],
  snapshot: ['创建云端快照', '上传当前数据的完整快照，供其他设备恢复。'],
  restore: ['从云端快照恢复', '读取远端快照并恢复数据。建议先创建本地备份。'],
  'prepare-retirement': [
    '准备更换主电脑',
    '暂停本机上传并生成交接凭证。请将凭证保存在安全位置，供新电脑使用。',
  ],
  'cancel-retirement': ['取消更换主电脑', '验证恢复密钥后，解除这台电脑的上传冻结。'],
  'complete-retirement': ['确认旧电脑已退出', '新电脑完成接管后，检查本机是否已退出。'],
  handover: ['接替原来的主电脑', '请提供旧电脑生成的交接凭证。本机会先备份数据，再接替旧电脑。'],
  'resume-handover': ['继续未完成的交接', '使用原保险库的恢复密钥继续上次中断的主电脑交接。'],
  'retire-mobile': ['移除旧手机', '使用手机生成的退出凭证，停止该设备向保险库发布新记录。'],
  rejoin: ['修复同步分歧', '先在本地备份，再隔离有分歧的数据并重新加入。仅在同步历史发生分歧时使用。'],
  'emergency-handover': [
    '紧急接管主电脑',
    '仅在旧电脑无法使用时执行。旧电脑将失去写入权限，尚未上传的记录可能永久丢失。',
  ],
} as const;
type Task = keyof typeof tasks;

export function RecoveryFields({
  recovery,
  password,
  setRecovery,
  setPassword,
}: {
  recovery: string;
  password: string;
  setRecovery: (s: string) => void;
  setPassword: (s: string) => void;
}) {
  return (
    <div className="os-fields">
      <label className="field">
        保险库恢复密钥
        <input
          type="password"
          autoComplete="off"
          value={recovery}
          placeholder="建库时保存的 LP2-…"
          onChange={(e) => setRecovery(e.target.value)}
        />
      </label>
      <label className="field">
        附加口令（设置过才需要）
        <input
          type="password"
          autoComplete="off"
          value={password}
          onChange={(e) => setPassword(e.target.value)}
        />
      </label>
    </div>
  );
}

export function StorageMaintenance({
  status,
  run,
  busy,
  error,
  clearError,
}: {
  status: Results['s3'];
  run: StorageRun;
  busy: boolean;
  error: string;
  clearError: () => void;
}) {
  const [task, setTask] = useState<Task>();
  const [ticket, setTicket] = useState('');
  const [backup, setBackup] = useState('');
  const [recovery, setRecovery] = useState('');
  const [password, setPassword] = useState('');
  const [receipt, setReceipt] = useState('');
  const needsKey =
    task &&
    ['cancel-retirement', 'retire-mobile', 'handover', 'resume-handover', 'emergency-handover'].includes(
      task,
    );
  const needsTicket = task === 'handover' || task === 'retire-mobile';
  const needsBackup = task === 'restore-backup';
  const frozen = status.freeze !== 'none';
  const active = status.enabled;
  function open(next?: Task) {
    clearError();
    setTask(next);
    setRecovery('');
    setPassword('');
    setTicket('');
    setReceipt('');
  }
  async function confirm(action: Task) {
    const result = await run(action, {
      ...(needsKey ? { recovery_key: recovery.trim(), passphrase: password } : {}),
      ...(needsTicket ? { ticket: ticket.trim() } : {}),
      ...(needsBackup ? { backup_id: backup.trim() } : {}),
    });
    setRecovery('');
    setPassword('');
    if (!result) return;
    if (result.backup_id) setBackup(result.backup_id);
    if (result.ticket || result.backup_id) setReceipt(result.ticket || result.backup_id || '');
    else open();
  }
  function item(key: Task) {
    return (
      <button
        key={key}
        className={'plain os-task' + (key === 'emergency-handover' ? ' danger' : '')}
        onClick={() => open(key)}
      >
        {tasks[key][0]}
        <ChevronRight />
      </button>
    );
  }
  return (
    <>
      <div className="os-tools">
        <details>
          <summary>
            备份与恢复
            <ChevronDown />
          </summary>
          {active && (
            <p className="small">
              {status.backup === 'backup_complete' ? '云端备份已验证' : '云端备份尚未完整验证'}
              {status.verified_at ? ' · ' + new Date(status.verified_at).toLocaleString() : ''}
              {status.missing || status.corrupt
                ? ' · 缺失 ' + status.missing + ' 项，损坏 ' + status.corrupt + ' 项'
                : ''}
            </p>
          )}
          {item('pre-merge-backup')}
          {item('restore-backup')}
          {active && (
            <>
              {item('backup-verify')}
              {status.writable && item('snapshot')}
              {item('restore')}
              {item('rejoin')}
            </>
          )}
        </details>
        <details>
          <summary>
            更换电脑与移除设备
            <ChevronDown />
          </summary>
          {active && !frozen && item('prepare-retirement')}
          {active && frozen && (
            <>
              {item('cancel-retirement')}
              {item('complete-retirement')}
            </>
          )}
          {active && item('retire-mobile')}
          {!active && (
            <>
              {item('handover')}
              {item('resume-handover')}
              {item('emergency-handover')}
            </>
          )}
        </details>
      </div>
      {task && (
        <Modal
          title={tasks[task][0]}
          onClose={() => {
            if (!busy) open();
          }}
        >
          {receipt ? (
            <>
              <label className="field">
                {task === 'pre-merge-backup' ? '本地备份编号' : '交接凭证'} · 请妥善保存
                <textarea
                  readOnly
                  rows={task === 'pre-merge-backup' ? 2 : 6}
                  value={receipt}
                  onFocus={(e) => e.target.select()}
                />
              </label>
              <div className="os-end">
                <button className="primary" onClick={() => open()}>
                  已保存
                </button>
              </div>
            </>
          ) : (
            <>
              <p>{tasks[task][1]}</p>
              <fieldset disabled={busy}>
                {needsKey && <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />}
                {needsTicket && (
                  <label className="field">
                    {task === 'handover' ? '旧电脑交接凭证' : '手机退出凭证'}
                    <textarea rows={4} value={ticket} onChange={(e) => setTicket(e.target.value)} />
                  </label>
                )}
                {needsBackup && (
                  <label className="field">
                    本地备份编号
                    <input
                      value={backup}
                      placeholder="32 位备份编号"
                      onChange={(e) => setBackup(e.target.value)}
                    />
                  </label>
                )}
                {error && (
                  <p className="danger" role="alert">
                    {error}
                  </p>
                )}
                <div className="os-end">
                  <button onClick={() => open()}>取消</button>
                  <button
                    disabled={Boolean(
                      (needsKey && !recovery.trim()) ||
                        (needsTicket && !ticket.trim()) ||
                        (needsBackup && !/^[a-f0-9]{32}$/.test(backup.trim())),
                    )}
                    className={task === 'emergency-handover' ? 'danger' : 'primary'}
                    onClick={() => void confirm(task)}
                  >
                    {busy ? '处理中…' : '确认' + tasks[task][0]}
                  </button>
                </div>
              </fieldset>
            </>
          )}
        </Modal>
      )}
    </>
  );
}
