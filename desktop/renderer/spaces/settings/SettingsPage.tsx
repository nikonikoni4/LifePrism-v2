import { useEffect, useRef, useState, type FC } from 'react';
import {
  Activity,
  ArrowLeft,
  AudioLines,
  Boxes,
  Camera,
  CodeXml,
  HardDrive,
  Monitor,
  PanelLeftClose,
  RefreshCw,
  Search,
  Settings,
  SlidersHorizontal,
} from 'lucide-react';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { HelpButton, useOpenHelp } from '@renderer/shared/help/Help';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Providers } from './Providers';
import { DeveloperCenter } from './DeveloperCenter';
import { General, Storage, Activity as Capture, Diagnostics, type ShellProps } from './System';
import { Sync } from './Sync';
import { Load, message, useSettings } from './parts';
import './settings.css';

const tabs = {
  general: ['通用', SlidersHorizontal, '设置启动与关闭行为。', '系统', '托盘 开机自启'],
  sync: ['设备与同步', RefreshCw, '', '系统', '配对 局域网 二维码'],
  storage: [
    '存储与媒体',
    HardDrive,
    '查看本机空间占用，管理日记镜像。',
    '系统',
    '空间 数据库 日记 镜像',
  ],
  providers: ['模型服务', Boxes, '', 'AI 服务', 'LLM provider 服务商 密钥 API 分类'],
  voice: ['语音转文字', AudioLines, '', 'AI 服务', 'ASR'],
  activity: [
    '活动采集',
    Monitor,
    '管理窗口采集、空闲判定和活动分类。',
    '电脑活动',
    '监控 轮询 idle 数据处理 自动分类 处理间隔 多用途应用',
  ],
  screen: ['屏幕截图', Camera, '', '电脑活动', '清理'],
  developer: ['开发者中心', CodeXml, '', '诊断', 'Agent 评测 日常监控 工具 调用 用量 分类监控'],
  status: [
    '服务与诊断',
    Activity,
    '检查后端、同步序列和日记镜像状态。',
    '诊断',
    'Python 重启 健康',
  ],
} as const;
type Tab = keyof typeof tabs;
export const SettingsPage: FC<PageComponentProps<'settings.home'>> = ({ params, nav }) => {
  const [tab, setTab] = useState<Tab>(
    params.classificationRun
      ? 'developer'
      : params.activitySettings
        ? 'activity'
        : params.tab === 'sync'
          ? 'sync'
          : 'providers',
  );
  const [compact, collapse] = useState(false),
    [search, filter] = useState('');
  const [busy, lock] = useState(false),
    [error, fail] = useState('');
  const input = useRef<HTMLInputElement>(null),
    main = useRef<HTMLElement>(null);
  const status = useBackendStatusStore((s) => s.status);
  const shell = useSettings('shell');
  const [title, Icon, description] = tabs[tab];
  useEffect(() => {
    if (params.classificationRun) setTab('developer');
    else if (params.activitySettings) setTab('activity');
    else if (params.tab === 'sync') setTab('sync');
  }, [params.activitySettings, params.classificationRun, params.tab]);
  useEffect(() => {
    function focus(e: KeyboardEvent) {
      if (e.ctrlKey && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        collapse(false);
        requestAnimationFrame(() => input.current?.focus());
      }
    }
    window.addEventListener('keydown', focus);
    return () => window.removeEventListener('keydown', focus);
  }, []);
  function go(k: Tab) {
    if (
      k === tab ||
      busy ||
      !window.dispatchEvent(new Event('lifeprism-before-navigation', { cancelable: true }))
    )
      return;
    setTab(k);
    filter('');
    fail('');
    if (main.current) main.current.scrollTop = 0;
  }
  const update: ShellProps['update'] = async (key, enabled) => {
    if (
      (key === 'mirror' || key === 'sync') &&
      !window.confirm(
        (key === 'sync' && enabled ? '开启后会监听局域网端口。' : '') +
          '此更改将重启本地服务并短暂中断同步，是否继续？',
      )
    )
      return;
    fail('');
    lock(true);
    try {
      await requestSettings({ kind: 'setShell', key, enabled });
      await shell.refetch();
    } catch (e) {
      fail(message(e));
    } finally {
      lock(false);
    }
  };
  const props = shell.data ? { shell: shell.data, update, busy } : null;
  const entries = (Object.keys(tabs) as Tab[]).filter(
    (k) =>
      (k !== 'developer' || shell.data?.developer) &&
      (tabs[k][0] + tabs[k][2] + tabs[k][3] + tabs[k][4])
        .toLowerCase()
        .includes(search.trim().toLowerCase()),
  );
  const item = (k: Tab) => {
    const [name, Symbol] = tabs[k];
    return (
      <button
        className={'nav ' + (k === tab ? 'active' : '')}
        key={k}
        aria-current={k === tab ? 'page' : undefined}
        title={name}
        onClick={() => go(k)}
      >
        <Symbol />
        <span>{name}</span>
      </button>
    );
  };
  const openIntro = useOpenHelp('intro');
  const showIntro = !!openIntro && '功能介绍 帮助 导览 复看'.includes(search.trim());
  const ready = status.state === 'ready';
  return (
    <div className={'lp-settings ' + (compact ? 'compact' : '')}>
      <aside>
        <div className="wordmark">
          <span className="brand">
            <Settings />
          </span>
          <span>设置</span>
          <button
            className="icon"
            title="折叠或展开导航"
            onClick={() => {
              collapse(!compact);
              filter('');
            }}
          >
            <PanelLeftClose />
          </button>
        </div>
        <label className="search">
          <Search />
          <input
            type="search"
            ref={input}
            value={search}
            onChange={(e) => filter(e.target.value)}
            placeholder="搜索设置"
            onKeyDown={(e) => {
              if (e.key !== 'Enter' || e.nativeEvent.isComposing) return;
              if (entries[0]) go(entries[0]);
              else if (showIntro) {
                // Enter would otherwise activate the dialog's newly focused close button.
                e.preventDefault();
                openIntro();
              }
            }}
          />
          <kbd>Ctrl K</kbd>
        </label>
        <nav>
          {nav.canGoBack && (params.classificationRun || params.activitySettings || params.tab === 'sync') && (
            <button
              className="nav"
              onClick={nav.goBack}
              title={params.tab === 'sync' ? '返回上一页' : '返回电脑监控'}
            >
              <ArrowLeft />
              <span>{params.tab === 'sync' ? nav.backLabel ?? '返回' : '返回电脑监控'}</span>
            </button>
          )}
          {['系统', 'AI 服务', '电脑活动'].map((g) => {
            const keys = entries.filter((k) => tabs[k][3] === g);
            return keys.length ? (
              <div key={g}>
                <div className="group">{g}</div>
                {keys.map(item)}
              </div>
            ) : null;
          })}
          {!entries.length && !showIntro && <div className="group">没有匹配的设置</div>}
        </nav>
        <div className="asideFoot">
          {showIntro && <HelpButton slot="intro" className="nav" />}
          {entries.includes('developer') && item('developer')}
          {entries.includes('status') && item('status')}
          <div className="service">
            <i className={'dot ' + (ready ? '' : 'amber')} />
            {ready ? '本地服务正常' : '本地服务未就绪'}
            <span className="grow" />
            Windows
          </div>
        </div>
      </aside>
      <main ref={main}>
        <div className="page">
          {tab !== 'providers' && tab !== 'sync' && tab !== 'developer' && (
            <header>
              <div>
                <h1>{title}</h1>
                <p>{description}</p>
              </div>
            </header>
          )}
          {error && (
            <p role="alert" className="danger">
              {error}
            </p>
          )}
          {busy && <p role="status">正在应用设置…</p>}
          {tab === 'status' ? (
            <Diagnostics />
          ) : tab === 'voice' || tab === 'screen' ? (
            <div className="empty">
              <Icon />
              暂未开放
            </div>
          ) : !props ? (
            <Load error={shell.error} />
          ) : tab === 'general' ? (
            <General {...props} />
          ) : !ready ? (
            <Load
              error={
                status.state === 'error' ? new Error('本地后端未就绪，请到服务与诊断重启') : null
              }
            />
          ) : tab === 'sync' ? (
            <Sync {...props} />
          ) : tab === 'storage' ? (
            <Storage {...props} />
          ) : tab === 'activity' ? (
            <Capture models={() => go('providers')} />
          ) : tab === 'developer' && props.shell.developer ? (
            <DeveloperCenter initialRun={params.classificationRun} nav={nav} />
          ) : (
            <Providers />
          )}
        </div>
      </main>
    </div>
  );
};

export default SettingsPage;
