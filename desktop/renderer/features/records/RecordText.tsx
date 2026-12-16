import { useState } from 'react';
import { ChevronDown, ChevronUp, Plus } from 'lucide-react';
import { ExpandableText } from '@renderer/shared/ui/ExpandableText';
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
  return (
    <div className="cr-text">
      <ExpandableText
        title={typeName}
        label={label}
        caption={
          body && collapsed && !value ? (
            <button type="button" onClick={() => collapse(false)}>
              <Plus size={16} />
              添加正文
            </button>
          ) : label + (inactive ? '（已停用）' : '')
        }
        actions={body && (!collapsed || value) && (
          <button
            type="button"
            aria-expanded={!collapsed}
            aria-label={collapsed ? '显示正文' : '收起正文'}
            onClick={() => collapse(!collapsed)}
          >
            {collapsed ? <ChevronDown size={17} /> : <ChevronUp size={17} />}
          </button>
        )}
        collapsed={collapsed}
        readOnly={readOnly}
        value={value}
        onChange={onChange}
        className={body ? 'cr-body-input' : 'cr-field-input'}
        placeholder={body ? '写下这一刻… 支持 Markdown' : undefined}
        rows={body ? 4 : 1}
        maxLength={body ? 100000 : undefined}
        backLabel="返回记录"
        saveHint="完成后请在表单中保存记录"
        renderMarkdown={(text) => <Markdown value={text} />}
      />
    </div>
  );
}
