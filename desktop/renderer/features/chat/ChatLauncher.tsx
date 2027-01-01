import { useId, useRef, useState, type ButtonHTMLAttributes, type ReactNode, type Ref } from 'react';
import { MessageCircleMore } from 'lucide-react';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';

export function ChatAvatar({ size }: { size: number }) {
  const id = useId();
  return (
    <svg className="chat-avatar" width={size} height={size} viewBox="0 0 80 80" aria-hidden="true">
      <defs>
        <linearGradient id={id} x1=".1" x2=".85" y1=".05" y2=".9">
          <stop stopColor="#b8dbdf" />
          <stop offset="1" stopColor="#5791a6" />
        </linearGradient>
      </defs>
      <rect width="80" height="80" fill={'url(#' + id + ')'} />
      <path d="M0 54Q33 20 80 43V80H0" fill="#35607a" opacity=".34" />
      <path d="m60 18 2-6 2 6 6 2-6 2-2 6-2-6-6-2Z" fill="#fff7da" />
      <path d="M9 83Q7 57 37 49Q63 49 72 85" fill="#f9e6c8" />
      <g transform="rotate(-7 40 41)">
        <path d="M18 55Q13 62 8 67L7 78L24 63Q51 74 58 57L55 53" fill="#bd5733" />
        <path d="M18 54Q34 64 57 52L58 60Q41 73 17 61" fill="#f29050" />
        <path d="M16 38Q15 24 21 13Q23 10 26 13L37 23Q42 22 47 24L58 18Q62 16 62 21L63 36Q68 41 66 49Q62 61 39 61Q18 61 13 50Q11 44 16 38Z" fill="#fff5e4" />
        <path d="M20 31Q19 23 23 18L31 26Q26 27 20 31M52 27L59 23L60 32" fill="#f1b99a" />
        <path d="M27 36L29 35M52 35L54 36" fill="none" stroke="#cfb091" strokeLinecap="round" strokeWidth="2" />
        {[29, 52].map((x) => (
          <g key={x}>
            <ellipse cx={x} cy="42" rx="2.7" ry="3.4" fill="#273c48" />
            <circle cx={x+1} cy="41" r=".9" fill="#fff" />
            <ellipse cx={x < 40 ? 24 : 57} cy="48" rx="4" ry="2.3" fill="#f4af90" opacity=".8" />
          </g>
        ))}
        <path d="M36 48q2 3 4-1q2 4 5 1" fill="none" stroke="#5b4642" strokeWidth="1.7" strokeLinecap="round" />
        <path d="M37 44Q40 43 43 44L40 47Z" fill="#935b54" />
      </g>
    </svg>
  );
}

interface LauncherProps {
  hidden: boolean;
  botName?: string;
  onOpen: () => void;
  companion?: { label: string; icon: ReactNode; onOpen: () => void };
  ref: Ref<HTMLButtonElement>;
}

export function ChatLauncher({ hidden, botName = '小屿', onOpen, ref, companion }: LauncherProps) {
  const phase = useDayPhase();
  const [top, setTop] = useState(61);
  const drag = useRef<{ start: number; id: number; moved: boolean } | null>(null);
  const gap = companion ? 60 : 0;
  const anchor = `clamp(${72 + gap}px, ${top}%, 100% - 36px)`;

  // Both buttons share the same anchor, including after dragging and resizing.
  function button(open: () => void, offset = 0): ButtonHTMLAttributes<HTMLButtonElement> {
    return {
      type: 'button',
      hidden,
      style: { top: `calc(${anchor} - ${offset}px)` },
      onPointerDown(e) {
        if (!e.isPrimary || e.button !== 0) return;
        drag.current = { start: e.clientY, id: e.pointerId, moved: false };
        e.currentTarget.setPointerCapture(e.pointerId);
      },
      onPointerMove(e) {
        const move = drag.current;
        if (!move || move.id !== e.pointerId || !e.currentTarget.hasPointerCapture(e.pointerId)) return;
        if (!move.moved && Math.abs(e.clientY - move.start) < 5) return;
        move.moved = true;
        setTop(Math.min(100, Math.max(0, (e.clientY + offset) / window.innerHeight * 100)));
      },
      onPointerCancel() { drag.current = null; },
      onClick(e) {
        if (!drag.current?.moved || e.detail === 0) open();
        drag.current = null;
      },
    };
  }

  return <>
    {companion && <button
      {...button(companion.onOpen, gap)}
      className="chat-launcher chat-companion"
      data-phase={phase}
      aria-label={companion.label}
      aria-haspopup="dialog"
      title={companion.label + ' · 可上下拖动'}
    >
      {companion.icon}
    </button>}
    <button
      {...button(onOpen)}
      ref={ref}
      className="chat-launcher"
      data-phase={phase}
      aria-label="打开聊天侧栏"
      aria-keyshortcuts="Control+J"
      title={`和${botName}聊聊（Ctrl + J）· 可上下拖动`}
    >
      <ChatAvatar size={42} />
      <span><MessageCircleMore size={13} /></span>
    </button>
  </>;
}
