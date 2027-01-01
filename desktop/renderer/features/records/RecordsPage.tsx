import { useEffect, useMemo, useState } from 'react';
import { useRecords } from './api';
import { recordDateRange } from './range';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  ArrowDownWideNarrow,
  ArrowUpWideNarrow,
  CalendarDays,
  ChartLine,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  Feather,
  Import,
  Layers,
  PanelLeft,
  PanelsTopLeft,
  Plus,
  Search,
  Settings2,
  Table2,
} from 'lucide-react';
import type { RecordTypeDto } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { recordsAdapter } from '@renderer/platform/recordsAdapter';
import { mediaKeys, useOwnerMedia, useOwnerTypeMedia } from '@renderer/features/media';
import { TypeManager, EntryEditor } from './Editors';
import { Badge, Feed, RecordsTable, Trends } from './Views';
import { displayItems, filterItems, type Item, type Change } from './model';
import './records.css';

const tabs = [
  ['手记', PanelsTopLeft],
  ['表格', Table2],
  ['图表', ChartLine],
] as const;
type Editor =
  | { mode: 'type'; initial?: RecordTypeDto }
  | { mode: 'entry'; initial: RecordTypeDto; item?: Item };

export default function RecordsPage(props: PageComponentProps<'records.home'>) {
  const status = useBackendStatusStore((s) => s.status);
  if (!status.instanceId || status.state !== 'ready')
    return <div className="cr-empty">等待本地服务连接…</div>;
  return (
    <Workspace
      {...props}
      key={status.instanceId}
      instance={status.instanceId}
      generation={status.connectionGen}
    />
  );
}

type DateRangeCalendarProps = {
  from: string;
  to: string;
  onApply: (from: string, to: string) => void;
  onClear: () => void;
};

function dateKey(date: Date) {
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const day = String(date.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

function dateAtNoon(key: string) {
  const [year = 0, month = 1, day = 1] = key.split('-').map(Number);
  return new Date(year, month - 1, day, 12);
}

function shiftDay(key: string, delta: number) {
  const date = dateAtNoon(key);
  date.setDate(date.getDate() + delta);
  return dateKey(date);
}

function dateLabel(key: string) {
  if (!key) return '结束日';
  const date = dateAtNoon(key);
  return `${date.getMonth() + 1}月${date.getDate()}日`;
}

function DateRangeCalendar({ from, to, onApply, onClear }: DateRangeCalendarProps) {
  const today = dateKey(new Date());
  const [draftFrom, setDraftFrom] = useState(from);
  const [draftTo, setDraftTo] = useState(to);
  const [month, setMonth] = useState(() => dateAtNoon(from || to || today));
  const first = new Date(month.getFullYear(), month.getMonth(), 1, 12);
  const mondayOffset = (first.getDay() + 6) % 7;
  const days = Array.from({ length: 42 }, (_, index) => {
    const day = new Date(month.getFullYear(), month.getMonth(), index - mondayOffset + 1, 12);
    return { date: day, key: dateKey(day) };
  });
  const selectedDays = draftFrom && draftTo
    ? Math.round((dateAtNoon(draftTo).getTime() - dateAtNoon(draftFrom).getTime()) / 86_400_000) + 1
    : 0;
  const choose = (key: string) => {
    if (!draftFrom || draftTo) {
      setDraftFrom(key);
      setDraftTo('');
    } else if (key < draftFrom) {
      setDraftFrom(key);
      setDraftTo(draftFrom);
    } else {
      setDraftTo(key);
    }
  };
  const moveMonth = (delta: number) => {
    setMonth(new Date(month.getFullYear(), month.getMonth() + delta, 1, 12));
  };
  const setQuickRange = (daysBack: number) => {
    const start = new Date();
    start.setDate(start.getDate() - daysBack + 1);
    setDraftFrom(dateKey(start));
    setDraftTo(today);
    setMonth(dateAtNoon(today));
  };
  const firstOfCurrentMonth = new Date(new Date().getFullYear(), new Date().getMonth(), 1, 12);
  const lastOfCurrentMonth = new Date(new Date().getFullYear(), new Date().getMonth() + 1, 0, 12);

  return (
    <div className="cr-popup cr-calendar" role="dialog" aria-label="日期范围">
      <div className="cr-calendar-range" aria-live="polite">
        <span className={!draftFrom ? 'pending' : ''}>{draftFrom ? dateLabel(draftFrom) : '请选择开始日'}</span>
        <b>至</b>
        <span className={draftFrom && !draftTo ? 'pending' : ''}>
          {draftTo ? dateLabel(draftTo) : draftFrom ? '请选择结束日' : '结束日'}
        </span>
      </div>
      <div className="cr-calendar-month">
        <button aria-label="上个月" onClick={() => moveMonth(-1)}><ChevronLeft size={18} /></button>
        <strong>{month.getFullYear()}年{month.getMonth() + 1}月</strong>
        <button aria-label="下个月" onClick={() => moveMonth(1)}><ChevronRight size={18} /></button>
        <button className="cr-calendar-today" onClick={() => setMonth(dateAtNoon(today))}>今天</button>
      </div>
      <div className="cr-calendar-weekdays" aria-hidden="true">
        {[...'一二三四五六日'].map((day) => <span key={day}>{day}</span>)}
      </div>
      <div className="cr-calendar-days">
        {days.map(({ date, key }) => {
          const between = !!draftFrom && !!draftTo && draftFrom <= key && key <= draftTo;
          const selected = key === draftFrom || key === draftTo;
          return (
            <button
              key={key}
              className={`${date.getMonth() !== month.getMonth() ? 'adjacent ' : ''}${between ? 'between ' : ''}${key === draftFrom ? 'start ' : ''}${key === draftTo ? 'end' : ''}`}
              aria-label={dateLabel(key)}
              aria-pressed={selected || between}
              aria-current={key === today ? 'date' : undefined}
              onClick={() => choose(key)}
            >
              {date.getDate()}
            </button>
          );
        })}
      </div>
      <div className="cr-calendar-quick">
        <button onClick={() => setQuickRange(7)}>最近7天</button>
        <button onClick={() => setQuickRange(30)}>最近30天</button>
        <button onClick={() => {
          setDraftFrom(dateKey(firstOfCurrentMonth));
          setDraftTo(dateKey(lastOfCurrentMonth));
          setMonth(dateAtNoon(today));
        }}>本月</button>
      </div>
      <div className="cr-calendar-actions">
        <button onClick={onClear}>恢复最近 7 天</button>
        <button className="cr-tool" disabled={!draftTo} onClick={() => onApply(draftFrom, draftTo)}>
          {draftTo ? `完成 · ${selectedDays}天` : '完成'}
        </button>
      </div>
    </div>
  );
}

function Workspace({
  instance, generation, params, nav,
}: PageComponentProps<'records.home'> & { instance: string; generation: number }) {
  const client = useQueryClient();
  const [scope, setScope] = useState(params.typeId ?? '');
  const [collapsed, toggle] = useState(false);
  const [tab, setTab] = useState<string>('手记');
  const [editor, edit] = useState<Editor>();
  const [query, search] = useState('');
  const [from, start] = useState('');
  const [to, end] = useState('');
  const [dateOpen, setDates] = useState(false);
  const [ascending, sort] = useState(false);
  const [loadedWeeks, setLoadedWeeks] = useState(1);
  const today = dateKey(new Date());
  const windowStart = from || shiftDay(today, -(loadedWeeks * 7 - 1));
  const loadRange = recordDateRange(windowStart, to || today);
  const { data, isError, refetch } = useRecords(instance, loadRange);
  const ownerIds = useMemo(() => (data?.entries ?? []).map((entry) => entry.id), [data?.entries]);
  const attachments = useOwnerTypeMedia('custom_record', { ownerIds, enabled: !!data });

  const { types, activeTypes, items, counts } = useMemo(() => {
    const counts = new Map<string, number>();
    const items = filterItems(displayItems(data, attachments.data), query, from, to);
    for (const { type } of items) {
      counts.set(type.id, (counts.get(type.id) ?? 0) + 1);
    }
    // History, direct links and the manager still need the complete manual schemas.
    const types = data?.types.filter((t) => t.source_kind === 'manual') ?? [];
    return { types, activeTypes: types.filter((t) => !t.archived), items, counts };
  }, [data, attachments.data, query, from, to]);

  const [requestedId, setRequestedId] = useState(params.entryId);
  const detail = useRecords(instance, { entryId: requestedId }, !!requestedId);
  const detailMedia = useOwnerMedia('custom_record', requestedId ?? '', { staleTime: 0 });
  const missing = detail.isSuccess && !detail.data.entries.some((row) => row.id === requestedId);
  const loadingDetail = detail.isFetching || detailMedia.isFetching;
  const detailError = detail.isError || (!missing && detailMedia.isError);
  useEffect(() => {
    // The editor needs a complete baseline. A failed media query does not mean zero attachments.
    if (!requestedId || editor || loadingDetail || detailError || !detail.data || !detailMedia.data) return;
    const item = displayItems(detail.data, detailMedia.data).find((row) => row.entry.id === requestedId);
    if (!item) return;
    if (item.type.source_kind === 'external') setScope('@external');
    edit({ mode: 'entry', initial: item.type, item });
    setRequestedId(undefined);
  }, [requestedId, detail.data, detailMedia.data, loadingDetail, detailError, editor]);

  const selected = types.find((t) => t.id === scope);
  const external = scope === '@external';
  const manual = scope === '@manual';
  const filtered = useMemo(() => {
    const result = items.filter(({ type }) => {
      if (external) return type.source_kind === 'external';
      if (selected) return type.id === selected.id && type.source_kind === 'manual';
      return !manual || type.source_kind === 'manual';
    });
    return ascending ? result.reverse() : result;
  }, [items, selected, manual, external, ascending]);

  const change: Change = async (id, syncSeq, command) => {
    await recordsAdapter.change({
      ...command,
      id,
      syncSeq,
      connectionGen: generation,
      expectedInstanceId: instance,
    });
    if (id === scope && (
      (command.action === 'delete' && command.collection === 'types') ||
      (command.action === 'type' && command.data.archived && !selected?.archived)
    )) setScope('');
    await Promise.all([
      client.invalidateQueries({ queryKey: ['records', instance] }),
      client.invalidateQueries({ queryKey: mediaKeys.ownerType(instance, 'custom_record') }),
    ]);
  };
  const create = () => {
    const initial = selected ?? activeTypes[0];
    edit(initial ? { mode: 'entry', initial } : { mode: 'type' });
  };
  const open = (item: Item) => setRequestedId(item.entry.id);
  const close = () => {
    setRequestedId(undefined);
    edit(undefined);
  };
  const clear = () => {
    start('');
    end('');
    search('');
    setLoadedWeeks(1);
    setDates(false);
  };
  const active = !!(from || to || query.trim());
  const emptyTitle = active ? '没有匹配的记录' : external ? '暂无外部导入记录' : manual ? '还没有手动记录' : '还没有记录';
  const searchNotice = query.trim() && !attachments.isSuccess
    ? attachments.isError ? '附件未加载，搜索结果可能不完整' : '正在搜索记录…'
    : undefined;
  const manualCount = items.filter((i) => i.type.source_kind === 'manual').length;
  const viewTypes = external
    ? (data?.types.filter((t) => t.source_kind === 'external') ?? [])
    : selected
      ? [selected]
      : manual ? types : (data?.types ?? []);
  const canLoadEarlier = !from && !to && (data?.hasEarlier ?? false);
  const loadEarlier = canLoadEarlier ? (
    <button className="cr-tool cr-more" onClick={() => setLoadedWeeks((weeks) => weeks + 1)}>
      加载更早 7 天
    </button>
  ) : null;
  return (
    <div className={'cr-root' + (collapsed ? ' cr-collapsed' : '')}>
      <aside className="cr-sidebar">
        <div className="cr-brand">
          <span>
            <Feather size={21} />
          </span>
          自定义记录
        </div>
        <button
          className="cr-item"
          aria-label="全部记录"
          aria-description={`${items.length} 条`}
          aria-pressed={!selected && !external && !manual}
          onClick={() => setScope('')}
        >
          <Layers size={18} />
          全部记录<small>{items.length}</small>
        </button>
        <button className="cr-item" aria-label="手动记录" aria-description={`${manualCount} 条`} aria-pressed={manual} onClick={() => setScope('@manual')}>
          <Feather size={18} />
          手动记录<small>{manualCount}</small>
        </button>
        <button className="cr-item" aria-label="外部导入" aria-description={`${items.length - manualCount} 条，只读`} aria-pressed={external} onClick={() => setScope('@external')}>
          <Import size={18} />
          外部导入<small>{items.length - manualCount}</small>
        </button>
        <div className="cr-group">
          记录类型
          <button aria-label="新建类型" disabled={!data} onClick={() => edit({ mode: 'type' })}>
            <Plus size={18} />
          </button>
        </div>
        <div className="cr-types">
          {activeTypes.map((t) => (
            <button
              key={t.id}
              className="cr-item"
              title={t.description || t.name}
              aria-pressed={scope === t.id}
              onClick={() => setScope(t.id)}
            >
              <Badge type={t} />
              <small>{counts.get(t.id) ?? 0}</small>
            </button>
          ))}
        </div>
        <button
          className="cr-item cr-manage"
          disabled={!data}
          onClick={() => edit({ mode: 'type', initial: selected ?? activeTypes[0] ?? types[0] })}
        >
          <Settings2 size={18} />
          管理类型
        </button>
      </aside>
      <main className="cr-main">
        <div className="cr-body">
          <header className="cr-header">
            {nav.canGoBack && (
              <button aria-label={'返回' + nav.backLabel} title={'返回' + nav.backLabel} onClick={nav.goBack}>
                <ArrowLeft size={18} />
              </button>
            )}
            <button aria-label="切换侧栏" aria-expanded={!collapsed} onClick={() => toggle(!collapsed)}>
              <PanelLeft size={18} />
            </button>
            <h1>{external ? '外部导入 · 只读' : (selected?.name ?? (manual ? '手动记录' : '全部记录'))}</h1>
            {selected?.archived && <small>已归档</small>}
            <small>{filtered.length} 条</small>
            <label className="cr-tool cr-search">
              <Search size={17} />
              <input
                type="search"
                aria-label="搜索记录"
                placeholder="搜索记录"
                value={query}
                onChange={(e) => search(e.target.value)}
              />
            </label>
            <div className="cr-dates">
              <button
                className="cr-tool"
                aria-expanded={dateOpen}
                onClick={() => setDates(!dateOpen)}
              >
                <CalendarDays size={17} />
                {from && to ? (from === to ? from : `${from} – ${to}`) : `最近 ${loadedWeeks * 7} 天`}
                <ChevronDown size={15} />
              </button>
              {dateOpen && (
                <DateRangeCalendar
                  from={from}
                  to={to}
                  onApply={(nextFrom, nextTo) => {
                    start(nextFrom);
                    end(nextTo);
                    setLoadedWeeks(1);
                    setDates(false);
                  }}
                  onClear={() => {
                    start('');
                    end('');
                    setLoadedWeeks(1);
                    setDates(false);
                  }}
                />
              )}
            </div>
            {selected?.archived ? (
              <button className="cr-tool" onClick={() => setScope('')}>
                <Layers size={17} />
                返回全部记录
              </button>
            ) : !external && (
              <button className="cr-tool cr-primary" onClick={create} disabled={!data}>
                <Plus size={19} />
                {activeTypes.length ? '新建记录' : '新建类型'}
              </button>
            )}
          </header>
          <nav className="cr-tabs">
            {tabs.map(([title, Icon]) => (
              <button key={title} aria-pressed={tab === title} onClick={() => setTab(title)}>
                <Icon size={18} />
                {title}
              </button>
            ))}
            {tab !== '图表' && (
              <button onClick={() => sort(!ascending)}>
                {ascending ? <ArrowUpWideNarrow size={17} /> : <ArrowDownWideNarrow size={17} />}
                {ascending ? '最早在前' : '最新在前'}
              </button>
            )}
          </nav>
          {(from || to) && (
            <button
              className="cr-value"
              onClick={() => {
                start('');
                end('');
              }}
            >
              {from || '最早'} 至 {to || '现在'} ×
            </button>
          )}
          {requestedId && !editor && (
            loadingDetail || (!missing && !detailError) ? <p role="status">正在打开记录…</p> : (
              <div role="alert">
                {detailError ? (
                  <button className="cr-error" onClick={() => {
                    void detail.refetch();
                    void detailMedia.refetch();
                  }}>
                    {detail.isError ? '记录详情加载失败，点击重试' : '详情附件加载失败，点击重试'}
                  </button>
                ) : '记录已删除或不存在。'}
                <button className="cr-tool" onClick={() => setRequestedId(undefined)}>关闭</button>
              </div>
            )
          )}
          {attachments.isError && (
            <button className="cr-error" onClick={() => void attachments.refetch()}>
              附件加载失败，点击重试
            </button>
          )}
          {isError ? (
            <div className="cr-empty" role="alert">
              加载记录失败
              <button className="cr-tool" onClick={() => void refetch()}>
                重试
              </button>
            </div>
          ) : !data ? (
            <div className="cr-empty" role="status">正在读取记录…</div>
          ) : tab === '图表' && (filtered.length > 0 || !active) ? (
            <>
              <Trends types={viewTypes} items={filtered} external={external} />
              {loadEarlier}
            </>
          ) : !filtered.length ? (
            <div className="cr-empty">
              <Feather size={32} />
              <h2>{searchNotice ?? emptyTitle}</h2>
              {active && (
                <button className="cr-tool" onClick={clear}>
                  清除筛选
                </button>
              )}
              {loadEarlier}
            </div>
          ) : tab === '表格' ? (
            <>
              <RecordsTable items={filtered} selected={selected} open={open} />
              {loadEarlier}
            </>
          ) : (
            <>
              <Feed items={filtered} open={open} />
              {loadEarlier}
            </>
          )}
        </div>
      </main>
      {editor?.mode === 'type' && (
        <TypeManager
          types={types}
          change={change}
          close={close}
          initial={editor.initial}
          viewRecords={(id) => {
            setScope(id);
            close();
          }}
        />
      )}
      {editor?.mode === 'entry' && (
        <EntryEditor
          instance={instance}
          types={types}
          change={change}
          close={close}
          item={editor.item}
          initial={editor.initial}
        />
      )}
    </div>
  );
}
