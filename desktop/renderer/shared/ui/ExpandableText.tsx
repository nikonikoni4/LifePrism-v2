import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import {
  ArrowLeft,
  Bold,
  Code,
  Eye,
  Heading1,
  Heading2,
  Italic,
  List,
  Maximize2,
  PenLine,
  Quote,
} from 'lucide-react';
import './expandableText.css';

interface ExpandableTextProps {
  title: string;
  label: string;
  caption?: ReactNode;
  actions?: ReactNode;
  value: string;
  onChange: (value: string) => void;
  className: string;
  rows?: number;
  placeholder?: string;
  maxLength?: number;
  required?: boolean;
  autoFocus?: boolean;
  collapsed?: boolean;
  readOnly?: boolean;
  renderMarkdown?: (value: string) => ReactNode;
  backLabel?: string;
  saveHint?: string;
}

const styles = [
  { name: '一级标题', icon: Heading1, prefix: '# ', sample: '标题' },
  { name: '二级标题', icon: Heading2, prefix: '## ', sample: '小标题' },
  { name: '加粗', icon: Bold, wrap: '**', sample: '重点' },
  { name: '斜体', icon: Italic, wrap: '*', sample: '斜体' },
  { name: '引用', icon: Quote, prefix: '> ', sample: '摘录' },
  { name: '列表', icon: List, prefix: '- ', sample: '列表项' },
  { name: '行内代码', icon: Code, wrap: '`', sample: '代码' },
];

// The two widths wrap text differently. Measure before hiding the source.
function scrollFraction(el: HTMLTextAreaElement | null) {
  if (!el) return undefined;
  const range = el.scrollHeight - el.clientHeight;
  return range > 0 ? el.scrollTop / range : undefined;
}

function transferPosition(
  source: HTMLTextAreaElement,
  target: HTMLTextAreaElement,
  fraction: number | undefined,
) {
  target.focus({ preventScroll: true });
  target.setSelectionRange(source.selectionStart, source.selectionEnd, source.selectionDirection);
  if (fraction !== undefined) {
    target.scrollTop = fraction * (target.scrollHeight - target.clientHeight);
  }
}

export function ExpandableText({
  title,
  label,
  caption = label,
  actions,
  value,
  onChange,
  className,
  rows,
  placeholder,
  maxLength,
  required,
  autoFocus,
  collapsed,
  readOnly = false,
  renderMarkdown,
  backLabel = '返回表单',
  saveHint = '返回后请在表单中保存',
}: ExpandableTextProps) {
  const [expanded, expand] = useState(false);
  const [preview, showPreview] = useState(readOnly);
  const dialog = useRef<HTMLDialogElement>(null);
  const compact = useRef<HTMLTextAreaElement>(null);
  const full = useRef<HTMLTextAreaElement>(null);
  const previewPosition = useRef<number | undefined>(undefined);
  const count =
    value.length.toLocaleString('zh-CN') +
    (maxLength ? ' / ' + maxLength.toLocaleString('zh-CN') : '') +
    ' 字';

  useLayoutEffect(() => {
    const el = dialog.current;
    if (!el) return;
    if (el.showModal) el.showModal();
    else el.open = true;
    const source = compact.current,
      target = full.current;
    if (source && target) {
      transferPosition(source, target, scrollFraction(source));
    }
    return () => el.close?.();
  }, [expanded]);

  function finish() {
    const source = full.current,
      target = compact.current;
    const fraction = preview ? previewPosition.current : scrollFraction(source);
    dialog.current?.close?.();
    if (source && target) {
      transferPosition(source, target, fraction);
    }
    expand(false);
  }

  function format(style: (typeof styles)[number]) {
    const el = full.current;
    if (!el) return;
    const end = el.selectionEnd;
    const start = style.prefix
      ? value.lastIndexOf('\n', el.selectionStart - 1) + 1
      : el.selectionStart;
    const selected = value.slice(start, end) || style.sample;
    const insert = style.prefix
      ? selected.replace(/^/gm, style.prefix)
      : style.wrap + selected + style.wrap;
    const next = value.slice(0, start) + insert + value.slice(end);
    if (maxLength && next.length > maxLength) return;
    const offset = style.prefix?.length ?? style.wrap?.length ?? 0;
    onChange(next);
    el.focus();
    requestAnimationFrame(() =>
      el.setSelectionRange(start + offset, start + insert.length - (style.wrap?.length ?? 0)),
    );
  }

  return (
    <>
      <div className="lp-text-line">
        <span>
          {caption}
          {required && ' *'}
        </span>
        <small>{maxLength || value.length > 0 ? count : null}</small>
        <button
          type="button"
          aria-haspopup="dialog"
          aria-label={(readOnly ? '展开阅读' : '展开编辑') + label}
          onClick={() => {
            showPreview(readOnly);
            expand(true);
          }}
        >
          <Maximize2 size={14} />
          展开
        </button>
        {actions}
      </div>
      {readOnly ? (
        !collapsed && (
          <div className="lp-text-excerpt">{renderMarkdown ? renderMarkdown(value) : value}</div>
        )
      ) : (
        <textarea
          ref={compact}
          hidden={collapsed}
          className={className}
          aria-label={label}
          placeholder={placeholder}
          rows={rows}
          required={required}
          autoFocus={autoFocus}
          maxLength={maxLength}
          value={value}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {expanded && (
        <dialog
          ref={dialog}
          className="lp-writer"
          aria-label={title + ' · ' + label}
          data-media-paste-allow="true"
          onCancel={(e) => {
            e.preventDefault();
            e.stopPropagation();
            finish();
          }}
        >
          <header>
            <button type="button" onClick={finish}>
              <ArrowLeft size={17} />
              {backLabel}
            </button>
            <h2>
              {title} · {label}
            </h2>
            {renderMarkdown && !readOnly && (
              <div className="lp-switch">
                <button
                  type="button"
                  aria-pressed={!preview}
                  onClick={() => {
                    showPreview(false);
                    requestAnimationFrame(() => full.current?.focus());
                  }}
                >
                  <PenLine size={15} />
                  写作
                </button>
                <button
                  type="button"
                  aria-pressed={preview}
                  onClick={() => {
                    if (!preview) previewPosition.current = scrollFraction(full.current);
                    showPreview(true);
                  }}
                >
                  <Eye size={16} />
                  预览
                </button>
              </div>
            )}
          </header>
          {renderMarkdown && !preview && (
            <div className="lp-format" role="group" aria-label="Markdown 格式">
              {styles.map((style) => (
                <button
                  type="button"
                  key={style.name}
                  aria-label={style.name}
                  title={style.name}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => format(style)}
                >
                  <style.icon size={18} />
                </button>
              ))}
            </div>
          )}
          {!readOnly && (
            <textarea
              hidden={preview}
              ref={full}
              value={value}
              aria-label={'编辑' + label}
              maxLength={maxLength}
              placeholder={renderMarkdown ? '开始写' + label + '…' : placeholder}
              onChange={(e) => onChange(e.target.value)}
            />
          )}
          {preview && (
            <div className="lp-preview">
              {value ? (renderMarkdown ? renderMarkdown(value) : value) : <small>暂无内容</small>}
            </div>
          )}
          <footer>
            <small>
              {renderMarkdown && 'Markdown · '}
              {count}
            </small>
            {!readOnly && (
              <>
                <span>{saveHint}</span>
                <button type="button" className="lp-writer-done" onClick={finish}>
                  完成编辑
                </button>
              </>
            )}
          </footer>
        </dialog>
      )}
    </>
  );
}
