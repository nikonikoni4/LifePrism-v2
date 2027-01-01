import { useEffect, useId, useRef, useState, type ReactNode } from 'react';
import {
  Archive, ArrowDown, ArrowUp, ChevronDown, ChevronRight, Ellipsis, Plus, X,
} from 'lucide-react';
import type { RecordFieldDto, RecordTypeDto } from '@bridge/types';
import { Badge, icons } from './Views';
import './typeManager.css';

export function TypeList({ types, current, select }: {
  types: RecordTypeDto[];
  current?: RecordTypeDto;
  select: (type?: RecordTypeDto) => void;
}) {
  const active = types.filter((type) => !type.archived);
  const archived = types.filter((type) => type.archived);
  const [expanded, setExpanded] = useState(() => !!current?.archived || !active.length);
  const selection = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    // The parent dialog opens after its children mount.
    const frame = requestAnimationFrame(() => selection.current?.scrollIntoView?.({ block: 'nearest' }));
    return () => cancelAnimationFrame(frame);
  }, [current?.id, expanded]);

  const row = (type: RecordTypeDto) => (
    <button
      key={type.id}
      ref={type.id === current?.id ? selection : undefined}
      className="cr-type-option"
      title={type.name}
      aria-pressed={type.id === current?.id}
      onClick={() => select(type)}
    >
      {type.archived
        ? <><Archive size={17} /><span>{type.name}</span></>
        : <Badge type={type} />}
    </button>
  );
  return (
    <nav className="cr-type-list" aria-label="选择要管理的类型">
      <button className="cr-tool" aria-pressed={!current} onClick={() => select()}>
        <Plus size={17} /> 新建类型
      </button>
      <h3>使用中</h3>
      {active.length ? (
        <div className="cr-type-options">{active.map(row)}</div>
      ) : <small>暂无使用中的类型</small>}
      {archived.length > 0 && (
        <>
          <button className="cr-type-archive" aria-expanded={expanded} onClick={() => setExpanded(!expanded)}>
            {expanded ? <ChevronDown size={16} /> : <ChevronRight size={16} />}
            已归档 <small>{archived.length}</small>
          </button>
          {expanded && <div className="cr-type-options">{archived.map(row)}</div>}
        </>
      )}
    </nav>
  );
}

// Native popovers stay above both scrolling panes and dismiss before the dialog on Escape.
export function MoreActions({ label, showLabel, children }: {
  label: string;
  showLabel?: boolean;
  children: ReactNode;
}) {
  const menuId = useId();
  return (
    <>
      <button className="cr-type-more" aria-label={label} title={label} popoverTarget={menuId}>
        <Ellipsis size={18} /> {showLabel && label}
      </button>
      <div
        popover="auto"
        id={menuId}
        className="cr-type-menu"
        onClick={(e) => e.currentTarget.hidePopover?.()}
      >
        {children}
      </div>
    </>
  );
}

export function TypeFields({ fields, saved, change }: {
  fields: RecordFieldDto[];
  saved: RecordFieldDto[];
  change: (fields: RecordFieldDto[]) => void;
}) {
  const existing = new Map(saved.map((f) => [f.field_key, f]));
  const highlights = fields.filter((f) => f.highlight).length;
  function update(i: number, changes: Partial<RecordFieldDto>) {
    change(fields.map((f, n) => n === i ? { ...f, ...changes } : f));
  }
  function move(i: number, delta: number) {
    const next = [...fields];
    next.splice(i + delta, 0, ...next.splice(i, 1));
    change(next);
  }
  function add() {
    change([...fields, {
      field_key: 'field_' + crypto.randomUUID().replaceAll('-', ''),
      display_name: '', kind: 'text', unit: '', active: true, highlight: false,
    }]);
  }
  return (
    <section className="cr-type-fields">
      <div className="cr-row">
        <h3>自定义字段</h3>
        <button className="cr-tool" onClick={add}><Plus size={16} /> 添加字段</button>
      </div>
      {!fields.length ? (
        <p>还没有自定义字段。只记录正文或媒体时，可以留空。</p>
      ) : (
        <table aria-label="自定义字段">
          <thead>
            <tr>
              <th>字段名称</th>
              <th>类型</th>
              <th>单位</th>
              <th title="最多选择两个重点字段">重点</th>
              <th aria-label="字段操作" />
            </tr>
          </thead>
          <tbody>
            {fields.map((field, i) => {
              const locked = existing.get(field.field_key);
              const limited = highlights >= 2 && !field.highlight;
              return (
                <tr key={field.field_key} className={field.active ? undefined : 'cr-field-inactive'}>
                  <td>
                    <input
                      aria-label="字段名称"
                      placeholder="字段名称"
                      autoFocus={!locked}
                      value={field.display_name}
                      maxLength={60}
                      disabled={!field.active}
                      onChange={(e) => update(i, { display_name: e.target.value })}
                    />
                  </td>
                  <td>
                    <select
                      aria-label="字段类型"
                      title={locked ? '保存后字段类型固定' : '保存后不能修改字段类型'}
                      value={field.kind}
                      disabled={!!locked}
                      onChange={(e) => update(i, { kind: e.target.value as RecordFieldDto['kind'], unit: '' })}
                    >
                      <option value="text">文本</option>
                      <option value="integer">整数</option>
                      <option value="float">小数</option>
                    </select>
                  </td>
                  <td>
                    {field.kind === 'text' ? <span>—</span> : (
                      <input
                        placeholder="可选"
                        aria-label="单位"
                        disabled={!field.active}
                        maxLength={20}
                        value={field.unit}
                        onChange={(e) => update(i, { unit: e.target.value })}
                      />
                    )}
                  </td>
                  <td>
                    {field.active ? (
                      <input
                        type="checkbox"
                        aria-label="重点"
                        title={limited ? '最多选择两个重点字段' : '在记录中突出显示'}
                        disabled={limited}
                        checked={field.highlight}
                        onChange={(e) => update(i, { highlight: e.target.checked })}
                      />
                    ) : locked?.active ? (
                      <button
                        className="cr-field-undo"
                        onClick={() => update(i, { active: true, highlight: locked.highlight && !limited })}
                      >撤销</button>
                    ) : <small>已停用</small>}
                  </td>
                  <td>
                    <MoreActions label={`字段操作 · ${field.display_name || i + 1}`}>
                      <button disabled={!i} onClick={() => move(i, -1)}>
                        <ArrowUp size={16} /> 上移
                      </button>
                      <button disabled={i === fields.length - 1} onClick={() => move(i, 1)}>
                        <ArrowDown size={16} /> 下移
                      </button>
                      {locked ? field.active && (
                        <button onClick={() => update(i, { active: false, highlight: false })}>
                          <Archive size={16} /> 停用字段
                        </button>
                      ) : (
                        <button onClick={() => change(fields.filter((f) => f !== field))}>
                          <X size={16} /> 移除字段
                        </button>
                      )}
                    </MoreActions>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      )}
      {fields.some((f) => !f.active && existing.get(f.field_key)?.active) && (
        <p role="status">保存后，停用的字段不能重新启用，历史值仍可查看。</p>
      )}
    </section>
  );
}

export function TypeAppearance({ draft, patch }: {
  draft: RecordTypeDto;
  patch: (changes: Partial<RecordTypeDto>) => void;
}) {
  return (
    <details
      className="cr-type-appearance"
      onToggle={(event) => {
        if (event.currentTarget.open) event.currentTarget.scrollIntoView?.({ block: 'nearest' });
      }}
    >
      <summary><ChevronRight size={17} /> 外观与排序</summary>
      <div className="cr-type-style">
        <div>
          图标
          <div className="cr-row cr-icons">
            {Object.entries(icons).map(([name, Icon]) => (
              <button
                key={name}
                aria-label={name}
                aria-pressed={draft.icon === name}
                onClick={() => patch({ icon: name })}
                style={{ color: draft.color }}
              >
                <Icon size={19} />
              </button>
            ))}
          </div>
        </div>
        <label>
          强调色
          <input type="color" value={draft.color} onChange={(e) => patch({ color: e.target.value })} />
        </label>
        <label>
          排序
          <input
            type="number"
            min="0"
            step="1"
            value={draft.sort_order}
            onChange={(e) => patch({ sort_order: Number(e.target.value) })}
          />
        </label>
      </div>
    </details>
  );
}
