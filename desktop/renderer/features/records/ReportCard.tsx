import { useEffect, useRef, useState } from 'react';
import { Settings2, X, ArrowUpRight } from 'lucide-react';
import type { CardProps, SettingsProps, Widget } from '@renderer/shared/widgets';
import { getTodayLocalDateKey, isoToLocalDateKey } from '@renderer/shared/time';
import { Loading, preview, clock } from '@renderer/shared/ui/Summary';
import { Books } from '@renderer/shared/ui/Illustrations';
import { recordDateRange, recordWindowOptions } from './home/records';
import { useRecords } from './api';

const binding = (widget: Widget) => ('options' in widget ? widget.options?.typeId : undefined);

export function ReportSettings({ instance, widget, apply, close }: SettingsProps) {
  const query = useRecords(instance, recordWindowOptions(getTodayLocalDateKey(), 7));
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const el = ref.current!;
    el.showModal();
    return () => el.close();
  }, []);
  const [id, select] = useState(binding(widget) ?? '');
  const types = query.data?.types.filter((t) => !t.archived && t.source_kind === 'manual') ?? [];
  const valid = !id || types.some((t) => t.id === id);
  return (
    <dialog ref={ref} className="record-settings" aria-label="自定义记录组件" onCancel={close}>
      <header>
        <h2>自定义记录组件</h2>
        <button aria-label="关闭" onClick={close}>
          <X size={16} />
        </button>
      </header>
      {!query.data ? (
        <Loading failed={query.isError} retry={query.refetch} />
      ) : (
        <label>
          记录类型
          <select value={id} onChange={(e) => select(e.target.value)}>
            <option value="">全部手动记录</option>
            {!valid && (
              <option value={id} disabled>
                原类型已不可用，请重新选择
              </option>
            )}
            {types.map((t) => (
              <option key={t.id} value={t.id}>
                {t.name}
              </option>
            ))}
          </select>
        </label>
      )}
      <footer className="lp-actions">
        <button className="lp-pill" onClick={close}>
          取消
        </button>
        <button
          className="lp-pill lp-primary"
          disabled={!valid || !query.data}
          onClick={() => apply({ ...widget, kind: 'records.list', options: id ? { typeId: id } : {} })}
        >
          应用
        </button>
      </footer>
    </dialog>
  );
}
export function RecordReport({ widget, instance, days, today, view, nav, frame, configure }: CardProps) {
  const query = useRecords(instance, recordDateRange(days[0] ?? today, days.at(-1) ?? today));
  const typeId = binding(widget);
  const type = query.data?.types.find((t) => t.source_kind === 'manual' && t.id === typeId);
  const name = type?.name ?? '自定义记录';
  const entries = (query.data?.entries ?? [])
    .filter((entry) => {
      if (entry.source_kind !== 'manual' || (typeId && entry.type_id !== typeId)) return false;
      const day = isoToLocalDateKey(entry.occurred_at);
      return day >= days[0]! && day <= days.at(-1)! && day <= today;
    })
    .sort((a, b) => Date.parse(b.occurred_at) - Date.parse(a.occurred_at));
  return frame({
    name,
    tools: (
      <button className="lp-ghost" onClick={configure} aria-label={'配置' + name}>
        <Settings2 size={16} />
        配置
      </button>
    ),
    extra: query.data && <span className="rp-meta">{entries.length} 条</span>,
    children: !query.data ? (
      <Loading failed={query.isError} retry={query.refetch} />
    ) : (
      <div className="rp-journal">
        {typeId && (!type || type.archived) ? (
          <button className="lp-ghost" onClick={configure}>
            记录类型已不可用，重新配置
          </button>
        ) : entries.length ? (
          entries.slice(0, widget.size === 'm' ? 6 : 3).map((e) => (
            <button
              key={e.id}
              className="rp-record"
              onClick={() =>
                nav.pushTarget({ targetId: 'records.home', params: { typeId: e.type_id, entryId: e.id } })
              }
            >
              <time>
                {view === 'daily' ? clock(e.occurred_at) : isoToLocalDateKey(e.occurred_at).slice(5)}
              </time>
              <span>
                {preview(e.content_md).title ||
                  query.data?.types.find((t) => t.id === e.type_id)?.name ||
                  '记录详情'}
              </span>
              <ArrowUpRight size={14} />
            </button>
          ))
        ) : (
          '这段时间没有手记'
        )}
        <Books />
      </div>
    ),
  });
}
