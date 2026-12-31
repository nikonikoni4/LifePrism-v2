import { createContext, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import { BookOpen, ChevronLeft, ChevronRight, CircleHelp, X } from 'lucide-react';
import { topicsAt, type HelpMedia, type HelpSlot, type HelpTopic } from './catalog';
import { helpPrompt } from './prompt';
import './help.css';

interface HelpAccess {
  topics: readonly HelpTopic[];
  open: (slot: HelpSlot) => void;
  welcome: () => void;
}
const HelpContext = createContext<HelpAccess | null>(null);

export function HelpProvider({ topics, preview = false, children }: {
  topics: readonly HelpTopic[];
  preview?: boolean;
  children: ReactNode;
}) {
  const [slot, open] = useState<HelpSlot | null>(null);
  const prompt = useMemo(() => helpPrompt(preview), [preview]);
  const access = useMemo(() => ({
    topics,
    open,
    welcome() {
      if (!document.querySelector('dialog[open], [aria-modal="true"]') &&
          prompt.claim(topicsAt(topics, 'intro'))) open('intro');
    },
  }), [topics, prompt]);
  const items = slot ? topicsAt(topics, slot) : [];
  useEffect(() => {
    if (slot && !items.length) open(null);
  }, [slot, items.length]);
  return (
    <HelpContext.Provider value={access}>
      {children}
      {slot && items.length > 0 && createPortal(
        <HelpDialog key={slot} slot={slot} items={items} prompt={prompt} close={() => open(null)} />,
        document.body,
      )}
    </HelpContext.Provider>
  );
}

// The shell decides when the main window is safe to interrupt. Empty slots consume no edition.
export function HelpWelcome({ ready, eligible = true }: { ready: boolean; eligible?: boolean }) {
  const access = useContext(HelpContext);
  const tried = useRef(false);
  useEffect(() => {
    // Once the user starts navigating, returning home must not trigger a delayed welcome.
    if (!eligible) {
      tried.current = true;
      return;
    }
    if (!ready || !access || tried.current || !topicsAt(access.topics, 'intro').length) return;
    function present() {
      if (document.visibilityState !== 'visible' || tried.current) return;
      tried.current = true;
      access?.welcome();
    }
    present();
    document.addEventListener('visibilitychange', present);
    return () => document.removeEventListener('visibilitychange', present);
  }, [ready, eligible, access]);
  return null;
}

// Hosts with an existing command, such as settings search, use the same availability rule as buttons.
export function useOpenHelp(slot: HelpSlot) {
  const access = useContext(HelpContext);
  if (!access || !topicsAt(access.topics, slot).length) return;
  return () => access.open(slot);
}

export function HelpButton({ slot, className }: { slot: HelpSlot; className?: string }) {
  const open = useOpenHelp(slot);
  if (!open) return null;
  const intro = slot === 'intro';
  const label = intro ? '功能介绍' : slot.startsWith('setting:') ? '配置说明' : '本页帮助';
  return (
    <button type="button" className={className ?? 'lp-help-question'} aria-label={label}
      title={label} aria-haspopup="dialog" onClick={open}>
      {intro ? <><BookOpen aria-hidden /><span>{label}</span></> : <CircleHelp size={18} aria-hidden />}
    </button>
  );
}

function Media({ media }: { media: HelpMedia }) {
  const [failed, setFailed] = useState(false);
  const [reduced, setReduced] = useState(() => window.matchMedia?.('(prefers-reduced-motion: reduce)').matches);
  if (failed) return <p className="lp-help-alt">{media.alt}</p>;
  if (reduced && media.kind !== 'image') {
    return <button className="lp-help-play" onClick={() => setReduced(false)}>播放示例 · {media.alt}</button>;
  }
  return (
    <div className="lp-help-media">
      {media.kind === 'video'
        ? <video src={media.url} aria-label={media.alt} muted autoPlay loop playsInline controls onError={() => setFailed(true)} />
        : <img src={media.url} alt={media.alt} onError={() => setFailed(true)} />}
    </div>
  );
}

function HelpDialog({ slot, items, prompt, close }: {
  slot: HelpSlot;
  items: readonly HelpTopic[];
  prompt: ReturnType<typeof helpPrompt>;
  close: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [selected, select] = useState(items[0]?.id);
  const [muted, setMuted] = useState(prompt.muted);
  const [saveError, setSaveError] = useState(false);
  const index = Math.max(0, items.findIndex(item => item.id === selected));
  const current = items[index]!;
  const intro = slot === 'intro';
  const name = intro ? '功能介绍' : slot.startsWith('setting:') ? '配置说明' : '本页帮助';
  useEffect(() => {
    const element = dialog.current!;
    element.showModal();
    return () => element.close();
  }, []);
  function step(by: number) {
    const next = items[index + by];
    if (next) select(next.id);
  }
  return (
    <dialog ref={dialog} className="lp-help" aria-label={name}
      data-compact={items.length === 1 && !current.media || undefined}
      onCancel={event => { event.preventDefault(); close(); }}
      onKeyDown={event => {
        if (event.target instanceof HTMLVideoElement) return;
        if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
          event.preventDefault();
          step(event.key === 'ArrowLeft' ? -1 : 1);
        }
        event.stopPropagation();
      }}>
      <header>
        <h2><BookOpen size={21} aria-hidden />{name}</h2>
        <button aria-label="关闭" onClick={close}><X size={20} /></button>
      </header>
      <div className="lp-help-layout">
        {items.length > 1 && (
          <nav aria-label="功能目录">
            {items.map((item, i) => (
              <button key={item.id} aria-current={i === index ? 'true' : undefined}
                onClick={() => select(item.id)}>
                <span>{String(i + 1).padStart(2, '0')}</span>{item.title}
              </button>
            ))}
          </nav>
        )}
        <article key={current.id} aria-live="polite">
          {current.media && <Media media={current.media} />}
          <div className="lp-help-copy">
            <span>{current.category}</span>
            <h3>{current.title}</h3>
            {current.text && <p>{current.text}</p>}
          </div>
        </article>
      </div>
      <footer>
        {intro && <label>
          <input type="checkbox" checked={muted} onChange={event => {
            const next = event.target.checked;
            const saved = prompt.setMuted(next);
            if (saved) setMuted(next);
            setSaveError(!saved);
          }} />
          不再自动提示
        </label>}
        {saveError && <span role="alert">偏好未保存，请重试</span>}
        {items.length > 1 && <div className="lp-help-step">
          <button aria-label="上一项" disabled={!index} onClick={() => step(-1)}><ChevronLeft size={18} /></button>
          <span>{index + 1} / {items.length}</span>
          <button aria-label="下一项" disabled={index === items.length - 1} onClick={() => step(1)}><ChevronRight size={18} /></button>
        </div>}
        <button className="lp-help-done" onClick={close}>完成</button>
      </footer>
    </dialog>
  );
}
