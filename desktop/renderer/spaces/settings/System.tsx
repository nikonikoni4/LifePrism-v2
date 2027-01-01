import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Power, PanelsTopLeft, FolderOpen, RefreshCw, Send, Server, Monitor } from 'lucide-react';
import type { Capture, ShellKey, ShellOptions } from '@bridge/settings';
import { ClassificationPanel } from './ClassificationPanel';
import { useReconcileAllDiaryMirror } from '@renderer/features/diary';
import { backendAdapter } from '@renderer/platform/backendAdapter';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { Panel, Row, Switch, Load, useSettings, message } from './parts';

export type ShellProps = {
  shell: ShellOptions;
  update: (key: ShellKey, v: boolean) => void;
  busy: boolean;
};
export function General({ shell, update, busy }: ShellProps) {
  return (
    <>
      <Panel title="启动与托盘">
        <Row
          label="开机自动启动"
          description={
            shell.canAutostart
              ? '登录 Windows 后自动启动 LifePrism。'
              : '安装版可用，开发环境不会更改 Windows 登录项。'
          }
          icon={<Power />}
        >
          <Switch
            label="开机自动启动"
            disabled={!shell.canAutostart || busy}
            value={shell.autostart}
            onChange={(v) => update('autostart', v)}
          />
        </Row>
        <Row
          label="关闭窗口后最小化到托盘"
          description="保留后台活动采集与同步服务。可从托盘菜单彻底退出。"
          icon={<PanelsTopLeft />}
        >
          <Switch
            label="关闭窗口后最小化到托盘"
            disabled={busy}
            value={shell.tray}
            onChange={(v) => update('tray', v)}
          />
        </Row>
      </Panel>
      <Panel title="文件传输助手">
        <Row
          label="启用文件传输"
          description="点击窗口右侧的纸飞机，与手机互传。优先使用已配对的局域网，离线时通过已授权的云端加密中转。关闭后停止传输，保留本机内容。"
          icon={<Send />}
        >
          <Switch
            label="启用文件传输"
            disabled={busy}
            value={shell.transfer}
            onChange={(v) => update('transfer', v)}
          />
        </Row>
      </Panel>
      <Panel title="开发者选项">
        <Row
          label="开发者模式"
          description="在设置中显示开发者中心。关闭后仍会在本机记录脱敏的 Agent 运行数据。"
        >
          <Switch
            label="开发者模式"
            disabled={busy}
            value={shell.developer}
            onChange={(v) => update('developer', v)}
          />
        </Row>
      </Panel>
    </>
  );
}
const size = (n: number) =>
  n > 1024 ** 3
    ? (n / 1024 ** 3).toFixed(2) + ' GB'
    : n >= 1024 ** 2
      ? (n / 1024 ** 2).toFixed(1) + ' MB'
      : Math.ceil(n / 1024) + ' KB';
function CheckDiary() {
  const mutation = useReconcileAllDiaryMirror();
  return (
    <div>
      <button disabled={mutation.isPending} onClick={() => mutation.mutate(false)}>
        <RefreshCw />
        {mutation.isPending ? '正在核对' : '立即核对'}
      </button>
      {mutation.error && <Load error={mutation.error} />}
      {mutation.data && (
        <p role="status">
          处理 {Object.keys(mutation.data.actions).length} 个日期，错误{' '}
          {Object.keys(mutation.data.errors).length} 项
        </p>
      )}
    </div>
  );
}
export function Storage({ shell, update, busy }: ShellProps) {
  const query = useSettings('storage'),
    d = query.data;
  if (!d) return <Load error={query.error} />;
  const rows = [
    ['个人媒体', d.media_bytes, '#3869bc'],
    ['屏幕截图', d.screenshot_bytes, '#50a58e'],
    ['数据库', d.database_bytes, '#d89948'],
  ] as const;
  return (
    <>
      <Panel
        title="本地空间"
        action={
          <button
            className="plain sub"
            onClick={() => void query.refetch()}
            disabled={query.isFetching}
          >
            <RefreshCw />
            刷新
          </button>
        }
      >
        <h1>{size(d.database_bytes + d.media_bytes + d.screenshot_bytes)}</h1>
        <div className="meter">
          {rows.map(([k, n, color]) => (
            <i key={k} style={{ background: color, flex: n }} />
          ))}
        </div>
        <div className="options">
          {rows.map(([k, n, color]) => (
            <span key={k}>
              <i className="dot" style={{ background: color }} /> {k} {size(n)}
            </span>
          ))}
        </div>
      </Panel>
      <Panel title="日记镜像">
        <Row
          label="Markdown 双向镜像"
          icon={<FolderOpen />}
          description={<code>{d.diary_directory}</code>}
        >
          <Switch
            label="Markdown 双向镜像"
            disabled={busy}
            value={shell.mirror}
            onChange={(v) => update('mirror', v)}
          />
        </Row>
        {shell.mirror && (
          <Row label="目录校验" description="检查本地 Markdown 文件与数据库中的日记。">
            <CheckDiary />
          </Row>
        )}
      </Panel>
    </>
  );
}

const states = {
  paused: '已暂停',
  starting: '正在启动',
  idle: '空闲',
  active: '采集中',
  error: '异常',
};
export function Activity({ models }: { models: () => void }) {
  const query = useSettings('capture', 2500);
  const [draft, edit] = useState<Capture | null>(null),
    [error, fail] = useState(''),
    [busy, lock] = useState(false);
  const d = query.data;
  if (!d) return <Load error={query.error} />;
  const config = draft ?? d.config;
  async function save(next: Capture, preserveDraft = false) {
    lock(true);
    fail('');
    try {
      await requestSettings({ kind: 'setCapture', data: next });
      await query.refetch();
      edit((form) => (preserveDraft && form ? { ...form, enabled: next.enabled } : null));
    } catch (e) {
      fail(message(e));
    } finally {
      lock(false);
    }
  }
  return (
    <>
      <Panel
        title="窗口活动"
        action={
          <span className="flex small">
            <i
              className={
                'dot ' + (d.status === 'active' ? '' : d.status === 'error' ? 'amber' : 'gray')
              }
            />
            {states[d.status]}
          </span>
        }
      >
        <Row
          label="后台采集"
          description="记录前台应用、窗口标题和起止时间。只判断输入活动，不保存按键内容。"
          icon={<Monitor />}
        >
          <Switch
            label="后台采集"
            disabled={busy}
            value={d.config.enabled}
            onChange={(enabled) => void save({ ...d.config, enabled }, true)}
          />
        </Row>
        <Row label="采集间隔" description="每隔 1 至 10 秒检查一次前台窗口。">
          <div className="flex">
            <input
              type="number"
              aria-label="采集间隔"
              disabled={busy}
              min={1}
              max={10}
              value={config.interval}
              onChange={(e) => edit({ ...config, interval: +e.target.value })}
            />
            秒
          </div>
        </Row>
        <Row
          label="空闲阈值"
          description="无有效键鼠输入达到阈值后停止计时。后台任务运行和标题更新不会延长时长。"
        >
          <div className="flex">
            <input
              aria-label="空闲阈值"
              disabled={busy}
              type="number"
              min={1}
              max={1440}
              value={config.idle_seconds / 60}
              onChange={(e) => edit({ ...config, idle_seconds: Math.round(+e.target.value * 60) })}
            />
            分钟
          </div>
        </Row>
        {draft && (
          <div className="flex end">
            <button disabled={busy} onClick={() => edit(null)}>
              取消
            </button>
            <button
              className="primary"
              disabled={
                busy ||
                config.idle_seconds < 60 ||
                config.idle_seconds > 86400 ||
                !Number.isInteger(config.interval) ||
                config.interval < 1 ||
                config.interval > 10
              }
              onClick={() => void save(config)}
            >
              应用参数
            </button>
          </div>
        )}
        {(d.error || error || query.error) && (
          <p role="alert" className="danger">
            {error || d.error || message(query.error)}
          </p>
        )}
      </Panel>
      <ClassificationPanel models={models} />
    </>
  );
}

export function Diagnostics() {
  const status = useBackendStatusStore((s) => s.status);
  const query = useQuery({
    queryKey: ['backend', 'health', status.connectionGen],
    queryFn: () => backendAdapter.getHealth(),
    enabled: status.state === 'ready',
  });
  const [error, fail] = useState('');
  const d = query.data;
  return (
    <>
      <Panel
        title="本地后端"
        action={
          <button
            className="plain"
            disabled={query.isFetching}
            onClick={() => void query.refetch()}
          >
            <RefreshCw />
            刷新
          </button>
        }
      >
        <Row
          label="Python 服务"
          description={status.errorDetail || status.state + ' · gen #' + status.connectionGen}
          icon={<Server />}
        >
          <button
            onClick={() => {
              if (window.confirm('重启期间本地服务将短暂中断，是否继续？'))
                void backendAdapter.restart().catch((e) => fail(message(e)));
            }}
          >
            重启本地服务
          </button>
        </Row>
        {error && <p className="danger">{error}</p>}
        {query.error && <Load error={query.error} />}
        <Row label="当前实例 ID">
          <code>{status.instanceId || '—'}</code>
        </Row>
        <Row label="同步序列 Sync Seq">{d?.current_sync_seq ?? '—'}</Row>
        <Row label="已注册同步表" description={d?.registered_tables.join(' · ')} />
      </Panel>
      <Panel title="镜像诊断">
        <Row
          label="日记镜像"
          description={
            d?.mirror_enabled
              ? '待重试 ' +
                d.mirror_pending_count +
                ' 项，需人工核对 ' +
                d.mirror_review_count +
                ' 项'
              : '未启用'
          }
        >
          {d?.mirror_enabled && <CheckDiary />}
        </Row>
        {Object.entries(d?.mirror_errors ?? {}).map(([k, v]) => (
          <Row key={k} label={k} description={String(v)} />
        ))}
      </Panel>
    </>
  );
}
