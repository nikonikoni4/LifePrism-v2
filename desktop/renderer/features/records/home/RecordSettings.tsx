import { useEffect, useRef, useState } from 'react';
import { X, Settings2 } from 'lucide-react';
import type { RecordConfig } from '@bridge/home';
import type { RecordTypeDto } from '@bridge/types';
import { modeNames, ranges, selectedFields } from './records';

export function RecordSettings({
  types,
  loading,
  failed,
  retry,
  initial,
  apply,
  close,
}: {
  types: RecordTypeDto[];
  loading: boolean;
  failed: boolean;
  retry: () => void;
  initial: RecordConfig | null;
  apply: (config: RecordConfig) => void;
  close: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const el = dialog.current!;
    el.showModal();
    return () => el.close();
  }, []);
  const [typeId, setType] = useState(initial?.typeId ?? '');
  const [mode, setMode] = useState<RecordConfig['mode']>(initial?.mode ?? 'recent');
  const [keys, setKeys] = useState(initial?.highlights ?? []);
  const [field, setField] = useState(initial?.mode === 'trend' ? initial.field : '');
  const [days, setDays] = useState<RecordConfig['days']>(initial?.days ?? 30);
  const available = types.filter((t) => !t.archived);
  const type = available.find((t) => t.id === typeId);
  const fields = type?.fields.filter((f) => f.active) ?? [];
  const numeric = fields.filter((f) => f.kind !== 'text');
  const highlights = type ? selectedFields(type, keys).map((f) => f.field_key) : [];
  const valid = !!type && (mode !== 'trend' || numeric.some((f) => f.field_key === field));
  function choose(id: string) {
    const next = available.find((t) => t.id === id);
    const fields = next?.fields.filter((f) => f.active) ?? [];
    const defaults = fields.filter((f) => f.highlight);
    setType(id);
    setKeys((defaults.length ? defaults.slice(0, 2) : fields.slice(0, 1)).map((f) => f.field_key));
    setField('');
    if (mode === 'trend' && !fields.some((f) => f.kind !== 'text')) setMode('recent');
  }
  function confirm() {
    if (!valid) return;
    const base = { typeId, days, highlights };
    apply(mode === 'trend' ? { ...base, mode, field } : { ...base, mode });
  }
  return (
    <dialog className="record-settings" ref={dialog} onCancel={close} aria-label="自定义记录组件">
      <header>
        <h2>
          <Settings2 className="lp-i" />
          自定义记录组件
        </h2>
        <button className="lp-ghost" aria-label="关闭" onClick={close}>
          <X className="lp-i" />
        </button>
      </header>
      <label>
        记录类型
        <select value={type?.id ?? ''} onChange={(e) => choose(e.target.value)}>
          <option value="" disabled>
            {typeId && !type ? '原类型已不可用，请重新选择' : '选择记录类型'}
          </option>
          {available.map((t) => (
            <option key={t.id} value={t.id}>
              {t.name}
            </option>
          ))}
        </select>
      </label>
      {loading && <p className="lp-sub">正在读取记录类型…</p>}
      {failed && (
        <button className="lp-ghost" onClick={retry}>
          暂时无法读取，点击重试
        </button>
      )}
      {!loading && !failed && !available.length && (
        <p className="lp-sub">暂无可用类型，请先到自定义记录中创建或恢复类型。</p>
      )}
      {type && (
        <>
          <fieldset>
            <legend>展示模式</legend>
            <div className="lp-line">
              {(Object.keys(modeNames) as RecordConfig['mode'][]).map((m) => (
                <button
                  key={m}
                  className="lp-pill"
                  aria-pressed={mode === m}
                  disabled={m === 'trend' && !numeric.length}
                  onClick={() => setMode(m)}
                >
                  {modeNames[m]}
                </button>
              ))}
            </div>
            <p className="lp-sub">
              {mode === 'recent'
                ? '小卡显示最新摘要，宽卡另列最近三条记录。'
                : mode === 'trend'
                  ? '小卡显示最新数值，宽卡另附近期折线图。'
                  : '小卡显示最新摘要，宽卡另附最近三张照片。'}
            </p>
            {!numeric.length && <p className="lp-sub">此类型没有可用的数值字段。</p>}
          </fieldset>
          {mode === 'trend' && (
            <label>
              趋势数值字段
              <select
                value={numeric.some((f) => f.field_key === field) ? field : ''}
                onChange={(e) => setField(e.target.value)}
              >
                <option value="" disabled>
                  选择数值字段
                </option>
                {numeric.map((f) => (
                  <option value={f.field_key} key={f.field_key}>
                    {f.display_name}
                    {f.unit ? '（' + f.unit + '）' : ''}
                  </option>
                ))}
              </select>
            </label>
          )}
          {fields.length > 0 && (
            <fieldset>
              <legend>重点字段 · 最多选两项</legend>
              <div className="lp-line">
                {fields.map((f) => {
                  const k = f.field_key,
                    checked = highlights.includes(k);
                  return (
                    <label key={k}>
                      <input
                        type="checkbox"
                        checked={checked}
                        disabled={!checked && highlights.length >= 2}
                        onChange={() =>
                          setKeys(checked ? highlights.filter((v) => v !== k) : [...highlights, k])
                        }
                      />
                      {f.display_name}
                    </label>
                  );
                })}
              </div>
            </fieldset>
          )}
          {highlights.length !== keys.length && (
            <p className="lp-sub">部分重点字段已停用，应用后将移除这些字段。</p>
          )}
          <fieldset>
            <legend>时间范围</legend>
            <div className="lp-line">
              {ranges.map((d) => (
                <button key={d} className="lp-pill" aria-pressed={days === d} onClick={() => setDays(d)}>
                  近 {d} 天
                </button>
              ))}
            </div>
          </fieldset>
        </>
      )}
      <footer className="lp-actions">
        <button onClick={close} className="lp-pill">
          取消
        </button>
        <button onClick={confirm} disabled={!valid} className="lp-pill lp-primary">
          应用
        </button>
      </footer>
    </dialog>
  );
}
