import { lazy, memo, Suspense, useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import {
  ArrowLeft,
  ArrowUp,
  CirclePlus,
  Maximize2,
  PanelLeft,
  PanelRight,
  Paperclip,
  Settings,
  Square,
  X,
} from 'lucide-react';
import type { Turn } from '@bridge/chat';
import type { NavTarget } from '@renderer/shared/navigation';
import { RecordActions, type RecordEvents } from './RecordActions';
import { useConversation } from './useConversation';
import { shellAdapter } from '@renderer/platform/windowAdapter';
import { formatLocalMonthDayTime } from '@renderer/shared/time';
import { Landscape } from '@renderer/shared/ui/Landscape';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';
import { ChatAvatar } from './ChatLauncher';
import { ChatSettingsView } from './ChatSettingsView';
import { ExampleThread } from './ExampleThread';
import { RecordPicker, type RecordPreview } from './RecordPicker';
import './chat.css';

export type ChatView = 'closed' | 'side' | 'full';
type ChatTab = 'chat' | 'settings';

interface PanelProps {
  navigation?: ReactNode;
  onVisit?: (target: NavTarget) => boolean;
  view: ChatView;
  overlay: boolean;
  width: number;
  onResize: (width: number) => void;
  onChange: (view: ChatView) => void;
  onEscape: () => void;
  onBotNameChange?: (name: string) => void;
}

const noTurns: Turn[] = [];

const SafeMarkdown = lazy(() =>
  import('@renderer/shared/markdown/SafeMarkdown').then((module) => ({ default: module.SafeMarkdown })),
);

// The composer changes on each keystroke. Leave previously rendered messages alone.
function Prose({ text }: { text: string }) {
  return (
    <Suspense fallback={<p className="whitespace-pre-wrap">{text}</p>}>
      <SafeMarkdown content={text} className="chat-prose" onOpenLink={(url) => void shellAdapter.openExternalSafe(url)} />
    </Suspense>
  );
}

const Message = memo(function Message({ turn, time, partial, retry, visit, decide }: RecordEvents & {
  turn: Turn; time: boolean; partial?: string; retry?: () => void;
}) {
  return (
    <article className="chat-exchange">
      {time && <time className="chat-time" dateTime={turn.created_at}>{formatLocalMonthDayTime(turn.created_at)}</time>}
      <div className="chat-mine">
        {turn.reference && <small>{turn.reference}</small>}
        <Prose text={turn.question} />
      </div>
      <div className="chat-answer">
        <ChatAvatar size={30} />
        <div className="min-w-0 flex-1">
          {turn.state === 'completed' ? <Prose text={turn.answer} />
            : turn.state === 'running' ? <p className="chat-stream">{partial || '正在回复…'}</p>
            : <div className="chat-notice">
              {turn.state === 'cancelled' ? '已停止回复' : turn.error || '回复已中断'}
              {retry && <button type="button" onClick={retry}>重新生成</button>}
            </div>}
          {Boolean(turn.actions?.length) && <RecordActions turn={turn} visit={visit} decide={decide} />}
        </div>
      </div>
    </article>
  );
});

export function ChatPanel({
  navigation,
  onVisit,
  view,
  overlay,
  width,
  onResize,
  onChange,
  onEscape,
  onBotNameChange,
}: PanelProps) {
  const chat = useConversation(view !== 'closed');
  const phase = useDayPhase();
  const messages = chat.page?.turns ?? noTurns;
  const [tab, setTab] = useState<ChatTab>('chat');
  const [sidebarCollapsed, setSidebarCollapsed] = useState(false);
  const [settingsDirty, setSettingsDirty] = useState(false);
  const [savedBotName, setSavedBotName] = useState<string | null>(null);

  const botName = savedBotName ?? chat.page?.bot_name ?? '小屿';
  const target = chat.page?.target;
  const waiting = chat.busy || !!chat.running;
  const follow = useRef(true);
  const anchor = useRef<{ first: number; height: number } | null>(null);
  const [draft, setDraft] = useState('');
  const [example, setExample] = useState(false);
  const [picker, setPicker] = useState(false);
  const [reference, setReference] = useState<RecordPreview | null>(null);
  const input = useRef<HTMLTextAreaElement>(null);
  const feed = useRef<HTMLDivElement>(null);
  const options = useRef<HTMLDivElement>(null);
  const ready = chat.ready;
  const full = view === 'full';
  const modal = full || overlay;
  const closed = view === 'closed';
  const inSettings = tab === 'settings';
  const visit = useCallback((dest: NavTarget) => {
    if (onVisit?.(dest) && modal) onChange('closed');
  }, [onVisit, modal, onChange]);

  useEffect(() => {
    onBotNameChange?.(botName);
  }, [botName, onBotNameChange]);

  const handleBotNameSaved = useCallback((nextName: string) => {
    setSavedBotName(nextName);
  }, []);

  useLayoutEffect(() => {
    setPicker(false);
    if (!closed && !inSettings) input.current?.focus({ preventScroll: true });
  }, [view, closed, overlay, inSettings]);

  useLayoutEffect(() => {
    const node = feed.current;
    if (!node || closed || inSettings) return;
    if (anchor.current && messages[0] && messages[0].seq < anchor.current.first) {
      node.scrollTop += node.scrollHeight - anchor.current.height;
      anchor.current = null;
    } else if (follow.current) node.scrollTop = node.scrollHeight;
  }, [messages, example, chat.partial, closed, inSettings]);

  useEffect(() => {
    if (!picker) return;
    function dismiss(e: Event) {
      if (!options.current?.contains(e.target as Node)) setPicker(false);
    }
    document.addEventListener('pointerdown', dismiss);
    document.addEventListener('focusin', dismiss);
    return () => {
      document.removeEventListener('pointerdown', dismiss);
      document.removeEventListener('focusin', dismiss);
    };
  }, [picker]);

  function submit(retry?: Turn) {
    const body = retry?.question ?? draft.trim();
    if (!body || waiting || !target || !ready) return;
    setPicker(false);
    setExample(false);
    follow.current = true;
    const quote = reference ? [reference.day, reference.label, reference.summary].join(' · ') : null;
    void chat.send(body, retry ? retry.reference : quote, retry, () => {
      if (!retry) {
        setDraft((current) => current === draft ? '' : current);
        setReference((current) => current === reference ? null : current);
      }
    });
    input.current?.focus();
  }

  return (
    <section
      role={modal ? 'dialog' : 'complementary'}
      aria-modal={modal || undefined}
      aria-label={`与${botName}聊天`}
      className="chat-panel"
      data-media-paste-ignore="true"
      hidden={closed}
      data-view={view}
      data-phase={phase}
      data-overlay={overlay}
      style={full || closed ? undefined : { width }}
      onKeyDown={(e) => {
        // Page-wide shortcuts in the underlying space must not handle editor keystrokes.
        e.stopPropagation();
        if (e.key === 'Escape' && !e.nativeEvent.isComposing) {
          e.preventDefault();
          if (picker) {
            setPicker(false);
            input.current?.focus();
          } else if (inSettings) {
            setTab('chat');
          } else onEscape();
        }
      }}
    >
      {navigation}
      {!overlay && view === 'side' && (
        <div
          className="chat-resize"
          role="separator"
          aria-orientation="vertical"
          aria-label="调整聊天侧栏宽度"
          title="拖动调整侧栏宽度，双击恢复默认"
          onDoubleClick={() => onResize(390)}
          onPointerDown={(e) => {
            if (e.button === 0) e.currentTarget.setPointerCapture(e.pointerId);
          }}
          onPointerMove={(e) => {
            if (e.currentTarget.hasPointerCapture(e.pointerId)) onResize(window.innerWidth - e.clientX);
          }}
        />
      )}

      {full && (
        <aside
          className="chat-sidebar"
          data-collapsed={sidebarCollapsed}
          aria-label="聊天左侧导航"
        >
          <div className="chat-sb-top">
            <button
              type="button"
              className="chat-sb-back"
              aria-label="返回原页面"
              title="返回原页面"
              onClick={() => onChange('closed')}
            >
              <ArrowLeft size={16} />
              <span className="chat-sb-label">返回</span>
            </button>
            <button
              type="button"
              className="chat-sb-collapse"
              aria-label={sidebarCollapsed ? '展开左侧栏' : '折叠左侧栏'}
              title={sidebarCollapsed ? '展开左侧栏' : '折叠左侧栏'}
              aria-expanded={!sidebarCollapsed}
              onClick={() => setSidebarCollapsed((current) => !current)}
            >
              <PanelLeft size={16} />
            </button>
          </div>

          <div className="chat-sb-group">对话</div>
          <nav className="chat-sb-nav" aria-label="聊天视图切换">
            <button
              type="button"
              className="chat-sb-item"
              aria-current={!inSettings ? 'page' : undefined}
              title={`与${botName}对话`}
              onClick={() => setTab('chat')}
            >
              <ChatAvatar size={22} />
              <span className="chat-sb-label">{botName}</span>
            </button>
          </nav>

          <div className="chat-sb-spacer" />

          <div className="chat-sb-foot">
            <button
              type="button"
              className="chat-sb-item"
              aria-current={inSettings ? 'page' : undefined}
              aria-label="聊天设置"
              title="聊天设置"
              onClick={() => setTab('settings')}
            >
              <Settings size={17} />
              <span className="chat-sb-label">设置</span>
              {settingsDirty && (
                <span className="chat-sb-dirty" aria-label="有未保存更改" title="有未保存更改" />
              )}
            </button>
            <div className="chat-sb-model">
              <strong>{target ? `${target.name} · ${target.model}` : '未选择默认模型'}</strong>
              <span>在系统「模型服务」切换模型</span>
            </div>
          </div>
        </aside>
      )}

      <div className="chat-main">
        {full && <Landscape phase={phase} />}
        <header className="chat-header">
          {!full && (
            <button
              type="button"
              aria-label={inSettings ? '返回对话' : '聊天设置'}
              title={inSettings ? '返回对话' : '聊天设置'}
              aria-pressed={inSettings}
              className="chat-side-settings-btn"
              onClick={() => setTab(inSettings ? 'chat' : 'settings')}
            >
              {inSettings ? <ArrowLeft /> : <Settings />}
              {!inSettings && settingsDirty && <span className="chat-btn-dot" />}
            </button>
          )}
          {!inSettings && <ChatAvatar size={36} />}
          <h2>{inSettings ? '聊天设置' : botName}</h2>
          {inSettings && <span className="chat-header-sub">· {botName}</span>}
          {!inSettings && (example || messages.length > 0) && (
            <button type="button" className="chat-example-link" onClick={() => setExample(!example)}>
              {example ? '退出示例' : '查看示例对话'}
            </button>
          )}
          <div className="chat-controls">
            {full ? (
              <button type="button" aria-label="切换到聊天侧栏" onClick={() => onChange('side')}>
                <PanelRight />侧栏
              </button>
            ) : (
              <>
                <button type="button" aria-label="全屏聊天" title="全屏聊天" onClick={() => onChange('full')}>
                  <Maximize2 />
                </button>
                <button type="button" aria-label="收起聊天" title="收起聊天" onClick={() => onChange('closed')}>
                  <X />
                </button>
              </>
            )}
          </div>
        </header>

        <ChatSettingsView
          active={!closed && inSettings}
          initialBotName={botName}
          onBotNameSaved={handleBotNameSaved}
          onDirtyChange={setSettingsDirty}
        />

        <div className="chat-conversation-pane" hidden={inSettings}>
          <div className="chat-scroll" ref={feed} onScroll={(event) => {
            const node = event.currentTarget;
            follow.current = node.scrollHeight - node.scrollTop - node.clientHeight < 64;
          }}>
            {example ? (
              <div className="chat-thread" aria-label="示例对话">
                <ExampleThread />
              </div>
            ) : messages.length ? (
              <div className="chat-thread" role="log" aria-label="聊天记录">
                {chat.page?.has_more && <button type="button" className="chat-earlier" disabled={chat.loadingEarlier}
                  onClick={() => {
                    if (feed.current) anchor.current = { first: messages[0]!.seq, height: feed.current.scrollHeight };
                    void chat.earlier();
                  }}>{chat.loadingEarlier ? '加载中…' : '加载更早的消息'}</button>}
                {messages.map((turn, index) => (
                  <Message key={turn.seq} turn={turn} visit={visit} decide={chat.decide}
                    time={!index || Date.parse(turn.created_at) - Date.parse(messages[index - 1]!.created_at) >= 300_000}
                    partial={turn.state === 'running' ? chat.partial : undefined}
                    retry={index === messages.length - 1 && target && ready && !waiting ? () => submit(turn) : undefined}
                  />
                ))}
              </div>
            ) : (
              <div className="chat-empty">
                <ChatAvatar size={68} />
                <h3>今天想聊点什么？</h3>
                <button type="button" className="chat-example-link" onClick={() => setExample(true)}>
                  查看示例对话
                </button>
              </div>
            )}
          </div>
          <footer className="chat-compose">
            <div className="chat-inputbox">
              {reference && (
                <div className="chat-attachment">
                  <Paperclip size={14} />
                  <span title={reference.summary}>{reference.day} · {reference.label} · {reference.summary}</span>
                  <button type="button" aria-label="移除引用" onClick={() => setReference(null)}>
                    <X size={14} />
                  </button>
                </div>
              )}
              <textarea
                ref={input}
                aria-label="聊天内容"
                aria-describedby="chat-hint"
                value={draft}
                placeholder={`和${botName}聊聊…`}
                rows={1}
                onChange={(event) => setDraft(event.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing && e.keyCode !== 229) {
                    e.preventDefault();
                    submit();
                  }
                }}
              />
              <div className="chat-tools">
                <div ref={options}>
                  <button
                    type="button"
                    aria-expanded={picker}
                    className="chat-attach"
                    onClick={() => setPicker(!picker)}
                  >
                    <CirclePlus size={17} />引用记录
                  </button>
                  {picker && (
                    ready ? (
                      <RecordPicker onPick={(record) => {
                        setReference(record);
                        setPicker(false);
                        input.current?.focus();
                      }} />
                    ) : <div className="chat-options" role="status">本地服务未连接，暂时无法引用记录</div>
                  )}
                </div>
                {waiting ? (
                  <button type="button" className="chat-send" aria-label="停止回复" title="停止回复"
                    disabled={!chat.running} onClick={() => void chat.stop()}><Square size={14} fill="currentColor" /></button>
                ) : (
                  <button type="button" className="chat-send" aria-label="发送消息" title="Enter 发送，Shift + Enter 换行"
                    disabled={!draft.trim() || !ready || !target} onClick={() => submit()}><ArrowUp size={20} /></button>
                )}
              </div>
            </div>
            <p id="chat-hint" role="status">
              {example ? '示例对话不会发送给模型' : !ready ? '本地服务未连接，草稿已保留' :
                chat.error || (target ? target.name + ' · ' + target.model : chat.page ? '请在设置的「模型服务」中选择默认模型' : '正在读取聊天记录…')}
              {ready && !example && (chat.error || (chat.page && !target)) &&
                <button className="chat-reload" type="button" onClick={() => void chat.refresh()}>刷新</button>}
            </p>
          </footer>
        </div>
      </div>
    </section>
  );
}
