import { useLayoutEffect, useRef, useState } from 'react';
import {
  ArrowLeft,
  Bold,
  ChevronDown,
  ChevronUp,
  Code,
  Eye,
  Heading1,
  Heading2,
  Italic,
  List,
  Maximize2,
  PenLine,
  Plus,
  Quote,
} from 'lucide-react';
import { SafeMarkdown } from '@renderer/shared/markdown/SafeMarkdown';
import { shellAdapter } from '@renderer/platform/windowAdapter';
import './recordText.css';

type TextProps = {
  typeName: string;
  label: string;
  body?: boolean;
  readOnly: boolean;
  inactive?: boolean;
  value: string;
  onChange: (value: string) => void;
};

const styles = [
  { name: '一级标题', icon: Heading1, prefix: '# ', sample: '标题' },
  { name: '二级标题', icon: Heading2, prefix: '## ', sample: '小标题' },
  { name: '加粗', icon: Bold, wrap: '**', sample: '重点' },
  { name: '斜体', icon: Italic, wrap: '*', sample: '斜体' },
  { name: '引用', icon: Quote, prefix: '> ', sample: '摘录' },
  { name: '列表', icon: List, prefix: '- ', sample: '列表项' },
  { name: '行内代码', icon: Code, wrap: '`', sample: '代码' },
];

// Inline and expanded editors wrap at different widths.
function transferPosition(source: HTMLTextAreaElement, target: HTMLTextAreaElement) {
  target.setSelectionRange(source.selectionStart, source.selectionEnd);
  const range = source.scrollHeight - source.clientHeight;
  if (range > 0) {
    target.scrollTop = (source.scrollTop / range) * (target.scrollHeight - target.clientHeight);
  }
}

function Markdown({ value }: { value: string }) {
  return (
    <SafeMarkdown
      content={value}
      className="cr-prose cr-reading"
      onOpenLink={(url) => void shellAdapter.openExternalSafe(url)}
    />
  );
}

export function RecordText({
  typeName,
  label,
  body = false,
  readOnly,
  inactive,
  value,
  onChange,
}: TextProps) {
  const [collapsed, collapse] = useState(false);
  const [expanded, expand] = useState(false);
  const [preview, showPreview] = useState(readOnly);
  const dialog = useRef<HTMLDialogElement>(null);
  const compact = useRef<HTMLTextAreaElement>(null);
  const full = useRef<HTMLTextAreaElement>(null);
  const maxLength = body ? 100000 : undefined;
  const count = value.length.toLocaleString('zh-CN') + ' 字';

  useLayoutEffect(() => {
    const el = dialog.current;
    if (!el) return;
    if (el.showModal) el.showModal();
    else el.open = true;
    const source = compact.current,
      target = full.current;
    if (source && target) {
      target.focus();
      transferPosition(source, target);
    }
    return () => el.close?.();
  }, [expanded]);

  function finish() {
    const source = full.current,
      target = compact.current;
    if (source && target) {
      transferPosition(source, target);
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
    <div className="cr-text">
      <div className="cr-text-line">
        {body && collapsed && !value ? (
          <button onClick={() => collapse(false)}>
            <Plus size={16} />
            添加正文
          </button>
        ) : (
          <span>
            {label}
            {inactive ? '（已停用）' : ''}
          </span>
        )}
        <small>{value.length > 0 && count}</small>
        <button
          aria-label={(readOnly ? '展开阅读' : '展开编辑') + label}
          onClick={() => {
            showPreview(readOnly);
            expand(true);
          }}
        >
          <Maximize2 size={14} />
          展开
        </button>
        {body && (!collapsed || value) && (
          <button
            aria-expanded={!collapsed}
            aria-label={collapsed ? '显示正文' : '收起正文'}
            onClick={() => collapse(!collapsed)}
          >
            {collapsed ? <ChevronDown size={17} /> : <ChevronUp size={17} />}
          </button>
        )}
      </div>
      {readOnly ? (
        !collapsed && (
          <div className="cr-text-excerpt">
            <Markdown value={value} />
          </div>
        )
      ) : (
        <textarea
          ref={compact}
          hidden={collapsed}
          className={body ? 'cr-body-input' : 'cr-field-input'}
          aria-label={label}
          placeholder={body ? '写下这一刻… 支持 Markdown' : undefined}
          rows={body ? 4 : 1}
          maxLength={maxLength}
          value={value}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {expanded && (
        <dialog
          ref={dialog}
          className="cr-writer"
          aria-label={typeName + ' · ' + label}
          onCancel={(e) => {
            e.preventDefault();
            e.stopPropagation();
            finish();
          }}
        >
          <header>
            <button onClick={finish}>
              <ArrowLeft size={17} />
              返回记录
            </button>
            <h2>
              {typeName} · {label}
            </h2>
            {!readOnly && (
              <div className="cr-switch">
                <button
                  aria-pressed={!preview}
                  onClick={() => {
                    showPreview(false);
                    requestAnimationFrame(() => full.current?.focus());
                  }}
                >
                  <PenLine size={15} />
                  写作
                </button>
                <button aria-pressed={preview} onClick={() => showPreview(true)}>
                  <Eye size={16} />
                  预览
                </button>
              </div>
            )}
          </header>
          {!preview && (
            <div className="cr-format" role="group" aria-label="Markdown 格式">
              {styles.map((style) => (
                <button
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
              placeholder={'开始写' + label + '…'}
              onChange={(e) => onChange(e.target.value)}
            />
          )}
          {preview && (
            <div className="cr-preview">
              {value ? <Markdown value={value} /> : <small>暂无内容</small>}
            </div>
          )}
          <footer>
            <small>Markdown · {count}</small>
            {!readOnly && (
              <>
                <span>完成后请在表单中保存记录</span>
                <button className="cr-tool cr-primary" onClick={finish}>
                  完成编辑
                </button>
              </>
            )}
          </footer>
        </dialog>
      )}
    </div>
  );
}
