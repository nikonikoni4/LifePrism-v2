import { useEffect, useMemo, useState } from 'react';
import { useRecords } from './api';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { useQueryClient } from '@tanstack/react-query';
import {
  ArrowLeft,
  ArrowDownWideNarrow,
  ArrowUpWideNarrow,
  CalendarDays,
  ChartLine,
  ChevronDown,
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
import type { MediaAttachmentDto, RecordTypeDto } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { recordsAdapter } from '@renderer/platform/recordsAdapter';
import { mediaKeys, useOwnerTypeMedia } from '@renderer/features/media';
import { TypeManager, EntryEditor } from './Editors';
import { Badge, Feed, RecordsTable, Trends } from './Views';
import { filterItems, type Item, type Change } from './model';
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

function Workspace({
  instance, generation, params, nav,
}: PageComponentProps<'records.home'> & { instance: string; generation: number }) {
  const client = useQueryClient();
  const { data, isError, isFetching, refetch } = useRecords(instance);
  const attachments = useOwnerTypeMedia('custom_record');
  const [scope, setScope] = useState(params.typeId ?? '');
  const [collapsed, toggle] = useState(false);
  const [tab, setTab] = useState<string>('手记');
  const [editor, edit] = useState<Editor>();
  const [query, search] = useState('');
  const [from, start] = useState('');
  const [to, end] = useState('');
  const [dateOpen, setDates] = useState(false);
  const [ascending, sort] = useState(false);

  const { types, items, counts } = useMemo(() => {
    const known = new Map(data?.types.map((t) => [t.id, t]));
    const media = new Map<string, MediaAttachmentDto[]>();
    for (const m of attachments.data ?? []) {
      if (!media.has(m.owner_id)) media.set(m.owner_id, []);
      media.get(m.owner_id)?.push(m);
    }
    const counts = new Map<string, number>();
    const items: Item[] = [];
    for (const entry of data?.entries ?? []) {
      const type = known.get(entry.type_id);
      if (type && type.source_kind === entry.source_kind) {
        counts.set(type.id, (counts.get(type.id) ?? 0) + 1);
        items.push({ type, entry, media: media.get(entry.id) ?? [] });
      }
    }
    return { types: data?.types.filter((t) => t.source_kind === 'manual') ?? [], items, counts };
  }, [data, attachments.data]);

  const [requestedId, setRequestedId] = useState(params.entryId);
  useEffect(() => {
    // Cached home data can predate the chat write. Wait for both refreshes.
    if (!requestedId || !data || isFetching || attachments.isPending || attachments.isFetching) return;
    const item = items.find((row) => row.entry.id === requestedId);
    if (item && !editor) {
      if (item.type.source_kind === 'external') setScope('@external');
      edit({ mode: 'entry', initial: item.type, item });
    }
    setRequestedId(undefined);
  }, [requestedId, data, isFetching, items, attachments.isPending, attachments.isFetching, editor]);

  const selected = types.find((t) => t.id === scope);
  const external = scope === '@external';
  const filtered = useMemo(() => {
    const subset = items.filter((i) =>
      external
        ? i.type.source_kind === 'external'
        : i.type.source_kind === 'manual' && (!selected || i.type.id === selected.id),
    );
    const result = filterItems(subset, query, from, to);
    return ascending ? result.reverse() : result;
  }, [items, selected, external, query, from, to, ascending]);

  const change: Change = async (id, syncSeq, command) => {
    await recordsAdapter.change({
      ...command,
      id,
      syncSeq,
      connectionGen: generation,
      expectedInstanceId: instance,
    });
    if (command.action === 'delete' && command.collection === 'types' && id === scope) setScope('');
    await Promise.all([
      client.invalidateQueries({ queryKey: ['records', instance] }),
      client.invalidateQueries({ queryKey: mediaKeys.ownerType(instance, 'custom_record') }),
    ]);
  };
  const create = () => {
    const initial = selected ?? types.find((t) => !t.archived);
    edit(initial ? { mode: 'entry', initial } : { mode: 'type' });
  };
  const open = (item: Item) => edit({ mode: 'entry', initial: item.type, item });
  const close = () => edit(undefined);
  const clear = () => {
    start('');
    end('');
    search('');
    setDates(false);
  };
  const active = !!(from || to || query);
  const total = items.filter((i) => i.type.source_kind === 'manual').length;
  const viewTypes = external
    ? (data?.types.filter((t) => t.source_kind === 'external') ?? [])
    : selected
      ? [selected]
      : types;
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
          aria-pressed={!selected && !external}
          onClick={() => setScope('')}
        >
          <Layers size={18} />
          全部记录<small>{total}</small>
        </button>
        <div className="cr-group">
          记录类型
          <button aria-label="新建类型" onClick={() => edit({ mode: 'type' })}>
            <Plus size={18} />
          </button>
        </div>
        <div className="cr-types">
          {types.map((t) => (
            <button
              key={t.id}
              className="cr-item"
              title={t.description || t.name}
              aria-pressed={scope === t.id}
              onClick={() => setScope(t.id)}
            >
              <Badge type={t} />
              {t.archived && <small>已归档</small>}
              <small>{counts.get(t.id) ?? 0}</small>
            </button>
          ))}
        </div>
        <hr />
        <button className="cr-item" aria-pressed={external} onClick={() => setScope('@external')}>
          <Import size={18} />
          外部导入
        </button>
        <button
          className="cr-item cr-manage"
          onClick={() => edit({ mode: 'type', initial: selected ?? types[0] })}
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
            <button aria-label="切换侧栏" onClick={() => toggle(!collapsed)}>
              <PanelLeft size={18} />
            </button>
            <h1>{external ? '外部导入' : (selected?.name ?? '全部记录')}</h1>
            <small>{filtered.length} 条</small>
            <label className="cr-tool cr-search">
              <Search size={17} />
              <input
                type="search"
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
                {from || to ? '日期范围' : '全部时间'}
                <ChevronDown size={15} />
              </button>
              {dateOpen && (
                <div className="cr-popup">
                  <label>
                    从
                    <input
                      type="date"
                      max={to}
                      value={from}
                      onChange={(e) => start(e.target.value)}
                    />
                  </label>
                  <label>
                    到
                    <input
                      type="date"
                      min={from}
                      value={to}
                      onChange={(e) => end(e.target.value)}
                    />
                  </label>
                  <div className="cr-row">
                    <button
                      onClick={() => {
                        start('');
                        end('');
                        setDates(false);
                      }}
                    >
                      全部时间
                    </button>
                    <button
                      className="cr-tool"
                      disabled={!!(to && from > to)}
                      onClick={() => setDates(false)}
                    >
                      完成
                    </button>
                  </div>
                </div>
              )}
            </div>
            {!external && (
              <button
                className="cr-tool cr-primary"
                onClick={create}
                disabled={!data || selected?.archived}
              >
                <Plus size={19} />
                {types.some((t) => !t.archived) ? '新建记录' : '新建类型'}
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
          {attachments.isError && (
            <button className="cr-error" onClick={() => void attachments.refetch()}>
              附件加载失败，点击重试
            </button>
          )}
          {isError ? (
            <div className="cr-empty">
              加载记录失败
              <button className="cr-tool" onClick={() => void refetch()}>
                重试
              </button>
            </div>
          ) : !data ? (
            <div className="cr-empty">正在读取记录…</div>
          ) : tab === '图表' ? (
            <Trends types={viewTypes} items={filtered} />
          ) : !filtered.length ? (
            <div className="cr-empty">
              <Feather size={32} />
              <h2>{active ? '没有匹配的记录' : external ? '暂无外部导入记录' : '还没有记录'}</h2>
              {active ? (
                <button className="cr-tool" onClick={clear}>
                  清除筛选
                </button>
              ) : (
                !external &&
                !selected?.archived && (
                  <button className="cr-tool" onClick={create}>
                    {types.some((t) => !t.archived) ? '写下第一条记录' : '创建记录类型'}
                  </button>
                )
              )}
            </div>
          ) : tab === '表格' ? (
            <RecordsTable items={filtered} selected={selected} open={open} />
          ) : (
            <Feed items={filtered} open={open} />
          )}
        </div>
      </main>
      {editor?.mode === 'type' && (
        <TypeManager types={types} change={change} close={close} initial={editor.initial} />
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
