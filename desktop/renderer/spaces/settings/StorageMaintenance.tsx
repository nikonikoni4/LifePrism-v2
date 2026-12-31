import { useState } from 'react';
import type { Results, SettingsCommand } from '@bridge/settings';
import { ChevronDown, ChevronRight } from 'lucide-react';
import { Modal } from './parts';

type Command = Extract<SettingsCommand, { kind: 's3' }>;
export type StorageRun = (
  action: Command['action'],
  data?: Command['data'],
  onInvalidPlan?: () => void,
) => Promise<Results['s3'] | undefined>;

const tasks = {
  'prepare-retirement': [
    '准备更换主电脑',
    '暂停本机上传并生成交接凭证。请将凭证保存在安全位置，供新电脑使用。',
  ],
  'cancel-retirement': ['取消更换主电脑', '验证恢复密钥后，解除这台电脑的上传冻结。'],
  'complete-retirement': ['确认旧电脑已退出', '新电脑完成接管后，检查本机是否已退出。'],
  handover: ['接替原来的主电脑', '请提供旧电脑生成的交接凭证。本机会先备份数据，再接替旧电脑。'],
  'resume-handover': ['继续未完成的交接', '使用原保险库的恢复密钥继续上次中断的主电脑交接。'],
  'retire-mobile': ['移除旧手机', '使用手机生成的退出凭证，停止该设备向保险库发布新记录。'],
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
      <details className="os-extra">
        <summary>
          旧库解锁选项
          <ChevronDown />
        </summary>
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
  const [recovery, setRecovery] = useState('');
  const [password, setPassword] = useState('');
  const [receipt, setReceipt] = useState('');
  const needsKey =
    task &&
    ['cancel-retirement', 'retire-mobile', 'handover', 'resume-handover', 'emergency-handover'].includes(
      task,
    );
  const useHello = status.recovery_saved && (task === 'retire-mobile' || task === 'cancel-retirement');
  const needsTicket = task === 'handover' || task === 'retire-mobile';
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
    });
    setRecovery('');
    setPassword('');
    if (!result) return;
    if (result.ticket) setReceipt(result.ticket);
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
                交接凭证 · 请妥善保存
                <textarea readOnly rows={6} value={receipt} onFocus={(e) => e.target.select()} />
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
                {useHello && (
                  <>
                    <p>通过 Windows Hello 验证后继续。</p>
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
                )}
                {needsKey && !useHello && (
                  <RecoveryFields {...{ recovery, password, setRecovery, setPassword }} />
                )}
                {needsTicket && (
                  <label className="field">
                    {task === 'handover' ? '旧电脑交接凭证' : '手机退出凭证'}
                    <textarea rows={4} value={ticket} onChange={(e) => setTicket(e.target.value)} />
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
                      (needsKey && !useHello && !recovery.trim()) || (needsTicket && !ticket.trim()),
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
