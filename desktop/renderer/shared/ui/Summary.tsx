import type { ReactNode } from 'react';
import { formatLocalClock } from '@renderer/shared/time';

export function Summary({
  title,
  excerpt,
  meta,
  art,
  children,
}: {
  title: string;
  excerpt?: string;
  meta?: ReactNode;
  art: ReactNode;
  children?: ReactNode;
}) {
  return (
    <div className="note-layout">
      <div className="snippet">
        <div className="lp-journal">
          <strong title={title}>{title}</strong>
          {excerpt && <span>{excerpt}</span>}
        </div>
        {meta && <div className="lp-meta">{meta}</div>}
      </div>
      {children && <div className="lp-extra">{children}</div>}
      {art}
    </div>
  );
}

export function preview(content: string) {
  const text = content
    .slice(0, 1200)
    .trim()
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^(?:#{1,6}|>|[-*+])\s+/gm, '')
    .replace(/[*~\x60]+/g, '');
  const [first = '', ...rest] = text
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter(Boolean);
  const cut = first.length > 24 ? (first.match(/^.{4,23}?[。！？.!?]/u)?.[0].length ?? 24) : first.length;
  return {
    title: first.slice(0, cut),
    excerpt: [first.slice(cut), ...rest].join(' ').trim().slice(0, 240),
  };
}

export const clock = (iso: string) => formatLocalClock(iso);

export function Loading({ failed, retry }: { failed: boolean; retry: () => void }) {
  return (
    <div className="lp-placeholder">
      {failed ? (
        <>
          <span>暂时无法读取</span>
          <button className="lp-ghost" onClick={retry}>
            重新加载
          </button>
        </>
      ) : (
        '正在加载…'
      )}
    </div>
  );
}
