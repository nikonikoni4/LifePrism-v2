import { lazy, memo, Suspense, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ArrowLeft, ArrowUp, CirclePlus, Maximize2, PanelRight, Paperclip, Square, X } from 'lucide-react';
import type { Turn } from '@bridge/chat';
import { useConversation } from './useConversation';
import { shellAdapter } from '@renderer/platform/windowAdapter';
import { Landscape } from '@renderer/shared/ui/Landscape';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';
import { ChatAvatar } from './ChatLauncher';
import { ExampleThread } from './ExampleThread';
import { RecordPicker, type RecordPreview } from './RecordPicker';
import './chat.css';

export type ChatView = 'closed' | 'side' | 'full';
interface PanelProps {
  view: ChatView;
  overlay: boolean;
  width: number;
  onResize: (width: number) => void;
  onChange: (view: ChatView) => void;
  onEscape: () => void;
}

const noTurns: Turn[] = [];

const stamp = new Intl.DateTimeFormat('zh-CN', {
  month: 'long', day: 'numeric', hour: '2-digit', minute: '2-digit', hour12: false,
});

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

const Message = memo(function Message({ turn, time, partial, retry }: {
  turn: Turn; time: boolean; partial?: string; retry?: () => void;
}) {
  return (
    <article className="chat-exchange">
      {time && <time className="chat-time" dateTime={turn.created_at}>{stamp.format(new Date(turn.created_at))}</time>}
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
        </div>
      </div>
    </article>
  );
});

export function ChatPanel({ view, overlay, width, onResize, onChange, onEscape }: PanelProps) {
  const chat = useConversation(view !== 'closed');
  const phase = useDayPhase();
  const messages = chat.page?.turns ?? noTurns;
  const [approved, setApproved] = useState('');
  const [confirm, setConfirm] = useState<{ destination: string; retry?: Turn } | null>(null);
  const target = chat.page?.target;
  const destination = target ? JSON.stringify([target.address, target.model, chat.page?.revision]) : '';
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

  useLayoutEffect(() => {
    setPicker(false);
    if (!closed) input.current?.focus({ preventScroll: true });
  }, [view, closed, overlay]);

  useLayoutEffect(() => {
    const node = feed.current;
    if (!node || closed) return;
    if (anchor.current && messages[0] && messages[0].seq < anchor.current.first) {
      node.scrollTop += node.scrollHeight - anchor.current.height;
      anchor.current = null;
    } else if (follow.current) node.scrollTop = node.scrollHeight;
  }, [messages, example, chat.partial, closed]);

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

  function submit(retry?: Turn, approve = false) {
    const body = retry?.question ?? draft.trim();
    if (!body || waiting || !target || !ready) return;
    setPicker(false);
    setExample(false);
    if (approved !== destination && (!approve || confirm?.destination !== destination)) {
      setConfirm({ destination, retry });
      return;
    }
    setApproved(destination);
    setConfirm(null);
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
      aria-label="与小屿聊天"
      className="chat-panel"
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
          if (confirm) setConfirm(null);
          else if (picker) {
            setPicker(false);
            input.current?.focus();
          } else onEscape();
        }
      }}
    >
      {full && <Landscape phase={phase} />}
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
      <header className="chat-header">
        {full && (
          <button type="button" aria-label="返回原页面" title="返回原页面" onClick={() => onChange('closed')}>
            <ArrowLeft />
          </button>
        )}
        <ChatAvatar size={36} />
        <h2>小屿</h2>
        {(example || messages.length > 0) && (
          <button type="button" className="chat-example-link" onClick={() => { setConfirm(null); setExample(!example); }}>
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
              <Message key={turn.seq} turn={turn}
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
            <button type="button" className="chat-example-link" onClick={() => { setConfirm(null); setExample(true); }}>
              查看示例对话
            </button>
          </div>
        )}
      </div>
      <footer className="chat-compose">
        {confirm && target && confirm.destination === destination && (
          <div className="chat-confirm" role="group" aria-label="确认发送范围">
            <strong>发送给 {target.name} · {target.model}</strong>
            <div>{target.address}</div>
            <p>会发送本条消息、主动引用的摘要和最近的对话内容。聊天历史保存在本机。</p>
            <div className="chat-confirm-actions">
              <button type="button" onClick={() => setConfirm(null)}>取消</button>
              <button type="button" disabled={!ready || (!confirm.retry && !draft.trim())}
                onClick={() => submit(confirm.retry, true)}>确认发送</button>
            </div>
          </div>
        )}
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
            placeholder="和小屿聊聊…"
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
    </section>
  );
}
