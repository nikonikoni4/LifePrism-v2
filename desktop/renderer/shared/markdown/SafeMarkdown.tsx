import React from 'react';
import ReactMarkdown from 'react-markdown';
import remarkGfm from 'remark-gfm';

interface SafeMarkdownProps {
  content: string;
  className?: string;
  onOpenLink?: (url: string) => void;
}

/**
 * Safe lightweight Markdown renderer:
 * - Disables raw HTML (default in react-markdown without rehype-raw)
 * - Blocks unsafe non-http(s) link protocols and delegates opening to a controlled handler
 * - Blocks arbitrary remote/local image embedding inside prose (media lives in MediaStrip)
 */
export const SafeMarkdown: React.FC<SafeMarkdownProps> = ({
  content,
  className = 'diary-markdown',
  onOpenLink,
}) => {
  return (
    <div className={className} data-testid="markdown-preview">
      <ReactMarkdown
        remarkPlugins={[remarkGfm]}
        urlTransform={(url) => {
          const trimmed = url.trim();
          if (/^https?:\/\//i.test(trimmed)) {
            return trimmed;
          }
          return '';
        }}
        components={{
          a: ({ href, children }) => {
            if (!href) {
              return <span>{children}</span>;
            }
            return (
              <a
                href={href}
                rel="noreferrer noopener"
                onClick={(e) => {
                  e.preventDefault();
                  onOpenLink?.(href);
                }}
              >
                {children}
              </a>
            );
          },
          img: ({ alt }) => (
            <span className="inline-block px-2 py-0.5 text-xs rounded bg-[#ebe5d7] text-[#6b522c]">
              [图片请通过顶部媒体区添加{alt ? `：${alt}` : ''}]
            </span>
          ),
          pre: ({ node: _node, className: elClass, ...props }) => (
            <pre {...props} className={elClass ? `${elClass} lp-scrollbar-x` : 'lp-scrollbar-x'} />
          ),
          table: ({ node: _node, className: elClass, ...props }) => (
            <table {...props} className={elClass ? `${elClass} lp-scrollbar-x` : 'lp-scrollbar-x'} />
          ),
        }}
      >
        {content}
      </ReactMarkdown>
    </div>
  );
};
