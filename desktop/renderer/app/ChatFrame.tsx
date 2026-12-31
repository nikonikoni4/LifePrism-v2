import { useEffect, useRef, useState, type ReactNode } from 'react';
import { PanelRightOpen } from 'lucide-react';
import { ChatLauncher, ChatPanel, type ChatView } from '@renderer/features/chat';
import { ModuleDock, type ModuleDockProps } from './ModuleDock';
import type { NavTarget } from '@renderer/shared/navigation';

type Props = Omit<ModuleDockProps, 'onOpenChat' | 'sideLauncher'> & {
  chatInstance: number;
  onVisit?: (target: NavTarget) => boolean;
  children: ReactNode;
};

// Opening chat leaves the page mounted. Only an explicit record link navigates.
export function ChatFrame({ children, chatInstance, onVisit, ...dock }: Props) {
  const [view, setView] = useState<ChatView>('closed');
  const [width, setWidth] = useState(390);
  const [botName, setBotName] = useState('小屿');
  const [viewport, setViewport] = useState(window.innerWidth);
  const previousFocus = useRef<HTMLElement | null>(null);
  const page = useRef<HTMLDivElement>(null);
  const launcher = useRef<HTMLButtonElement>(null);
  const fromSide = useRef(false);
  const minimumPage = dock.activeSpace === 'home' ? 580 : 880;
  const maxWidth = Math.min(520, viewport - minimumPage);
  const overlay = view === 'side' && maxWidth < 360;
  const modal = view === 'full' || overlay;

  function changeView(next: ChatView) {
    if (view === 'closed') {
      const focus = document.activeElement;
      previousFocus.current =
        focus instanceof HTMLElement && page.current?.contains(focus) ? focus : launcher.current;
    }
    if (next === 'full') fromSide.current = view === 'side';
    setView(next);
  }

  useEffect(() => {
    const resize = () => setViewport(window.innerWidth);
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, []);

  useEffect(() => {
    if (view !== 'closed' || !previousFocus.current) return;
    const target = previousFocus.current;
    previousFocus.current = null;
    (target.isConnected ? target : launcher.current)?.focus({ preventScroll: true });
  }, [view]);

  useEffect(() => {
    function shortcut(event: KeyboardEvent) {
      if (event.isComposing || event.defaultPrevented || event.repeat) return;
      const toggle = event.ctrlKey && !event.altKey && !event.shiftKey && event.key.toLowerCase() === 'j';
      // Clicking a paragraph can leave focus on the document instead of a chat control.
      const escape = event.key === 'Escape' && view !== 'closed' &&
        (event.target === document.body || event.target === document || event.target === window);
      if (!toggle && !escape) return;
      if (document.querySelector('dialog[open], [role="dialog"][aria-modal="true"]:not(.chat-panel)')) return;
      event.preventDefault();
      event.stopPropagation();
      const returnToSide = escape && view === 'full' && fromSide.current;
      changeView(view === 'closed' || returnToSide ? 'side' : 'closed');
    }
    window.addEventListener('keydown', shortcut, true);
    return () => window.removeEventListener('keydown', shortcut, true);
  }, [view]);

  // The full-screen dialog owns its navigation. Keep the underlying editor inert.
  const navigation = (
    <ModuleDock
      entries={dock.entries}
      sideLauncher={!dock.floating && view === 'closed' && (
        <button
          ref={launcher}
          type="button"
          aria-label="打开聊天侧栏"
          aria-keyshortcuts="Control+J"
          title={`和${botName}聊聊 · 打开侧栏 (Ctrl + J)`}
          onClick={() => changeView('side')}
          className="grid h-8 w-8 shrink-0 cursor-pointer place-items-center rounded-lg hover:bg-slate-400/15 focus-visible:outline-2 focus-visible:outline-blue-500"
        >
          <PanelRightOpen size={16} />
        </button>
      )}
      floating={view !== 'full' && dock.floating}
      activeSpace={view === 'full' ? 'chat' : dock.activeSpace}
      onOpenChat={() => {
        if (view !== 'full') changeView('full');
      }}
      onSelectSpace={(space) => {
        const allowed = dock.onSelectSpace(space);
        if (allowed && view === 'full') changeView('closed');
        return allowed;
      }}
    />
  );
  return (
    <div className="relative flex h-screen w-screen overflow-hidden">
      <div className="relative flex min-w-0 flex-1 flex-col overflow-hidden" inert={modal}>
        {view !== 'full' && navigation}
        <div ref={page} className="flex min-h-0 flex-1 flex-col">
          {children}
        </div>
        {dock.floating && (
          <ChatLauncher ref={launcher} hidden={view !== 'closed'} botName={botName} onOpen={() => changeView('side')} />
        )}
      </div>
      {overlay && (
        <div className="fixed inset-0 z-[60] bg-slate-950/20" onClick={() => changeView('closed')} />
      )}
      <ChatPanel
        key={chatInstance}
        onVisit={onVisit}
        navigation={view === 'full' ? navigation : null}
        view={view}
        overlay={overlay}
        width={overlay ? 390 : Math.min(width, maxWidth)}
        onResize={(w) => setWidth(Math.max(340, Math.min(w, maxWidth)))}
        onChange={changeView}
        onEscape={() => changeView(view === 'full' && fromSide.current ? 'side' : 'closed')}
        onBotNameChange={setBotName}
      />
    </div>
  );
}
