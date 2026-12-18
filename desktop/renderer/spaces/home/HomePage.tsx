import { useEffect, useRef, useState } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  ArrowUpRight,
  Check,
  GripVertical,
  Plus,
  RotateCcw,
  SlidersHorizontal,
  Undo2,
} from 'lucide-react';
import type { Widget } from '@bridge/home';
import { formatChineseDate } from '@renderer/features/diary';
import { useRecords } from '@renderer/features/records';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { homeAdapter } from '@renderer/platform/homeAdapter';
import { registerQuitFlushHandler } from '@renderer/platform/quitFlushRegistry';
import {
  getTodayLocalDateKey,
  type PageComponentProps,
  type PageNavContext,
  type NavTarget,
} from '@renderer/shared/navigation';
import { ActivityCard } from './ActivityCard';
import { DiaryCard, MoodCard, PrincipleCard } from './MindCards';
import { RecordCard } from './RecordCard';
import { RecordSettings } from './RecordSettings';
import { Landscape } from '@renderer/shared/ui/Landscape';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';
import { Loading } from './Summary';
import { Library, Toolbar, definitions } from './Editor';
import { arrange, defaultWidgets, moveWidget } from './layout';
import './home.css';

function target(widget: Widget, today: string): NavTarget {
  switch (widget.kind) {
    case 'diary':
      return { targetId: 'diary.day', params: { date: today, initialMode: 'read' } };
    case 'mood':
      return { targetId: 'mindspace.mood', params: {} };
    case 'activity':
      return { targetId: 'activity.home', params: { initialPage: 'overview' } };
    case 'record':
      return { targetId: 'records.home', params: { typeId: widget.config?.typeId } };
    case 'principle':
      return {
        targetId: widget.source === 'values' ? 'mindspace.values' : 'mindspace.commitments',
        params: {},
      };
  }
}

function useToday() {
  const [today, setToday] = useState(() => getTodayLocalDateKey());
  useEffect(() => {
    const tick = () => setToday(getTodayLocalDateKey());
    const timer = setInterval(tick, 30000);
    window.addEventListener('focus', tick);
    return () => {
      clearInterval(timer);
      window.removeEventListener('focus', tick);
    };
  }, []);
  return today;
}

function useLeaveGuard(dirty: boolean, busy: boolean) {
  useEffect(() => {
    if (!dirty && !busy) return;
    function leave(e: Event) {
      if (busy || !window.confirm('首页布局尚未保存。放弃更改并离开？')) e.preventDefault();
    }
    const dispose = registerQuitFlushHandler(async () => ({
      ok: !busy && window.confirm('首页布局尚未保存。放弃更改并退出？'),
      reason: '请先处理首页布局的更改',
    }));
    window.addEventListener('lifeprism-before-navigation', leave);
    return () => {
      dispose();
      window.removeEventListener('lifeprism-before-navigation', leave);
    };
  }, [busy, dirty]);
}

function Canvas({ instance, nav }: { instance: string; nav: PageNavContext }) {
  const today = useToday();
  const date = formatChineseDate(today);
  const grid = useRef<HTMLDivElement>(null);
  const [width, setWidth] = useState(0);
  const client = useQueryClient();
  const queryKey = ['home', instance];
  const layout = useQuery({
    queryKey,
    queryFn: async () => (await homeAdapter.load(instance))?.widgets ?? defaultWidgets(),
    staleTime: Infinity,
  });
  const [draft, setDraft] = useState<Widget[] | null>(null);
  const [removed, setRemoved] = useState<{ widget: Widget; index: number }[]>([]);
  const [library, setLibrary] = useState(false);
  const [configId, configure] = useState<string>();
  const [adding, setAdding] = useState<Extract<Widget, { kind: 'record' }>>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [drag, setDrag] = useState<number>();
  const [over, setOver] = useState<number>();
  const items = draft ?? layout.data ?? [];
  const { cells, columns } = arrange(items, width);
  const records = useRecords(instance, !!adding || items.some((w) => w.kind === 'record'));
  const types = records.data?.types.filter((t) => t.source_kind === 'manual') ?? [];
  const configuring = adding ?? items.find((w) => w.id === configId);
  useLeaveGuard(!!draft && JSON.stringify(draft) !== JSON.stringify(layout.data), busy);

  useEffect(() => {
    const element = grid.current;
    if (!element || typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(() => setWidth(element.clientWidth));
    observer.observe(element);
    return () => observer.disconnect();
  }, [layout.isSuccess]);

  function resetEditor() {
    setDraft(null);
    setRemoved([]);
    setLibrary(false);
    setError('');
    configure(undefined);
  }
  async function save() {
    if (!draft || busy) return;
    setBusy(true);
    try {
      await homeAdapter.save(instance, { version: 1, widgets: draft });
      client.setQueryData(queryKey, draft);
      resetEditor();
    } catch {
      setError('未能保存首页布局，更改已保留，请重试。');
    } finally {
      setBusy(false);
    }
  }
  function update(widget: Widget) {
    setDraft(items.map((w) => (w.id === widget.id ? widget : w)));
  }
  function add(widget: Widget) {
    if (widget.kind === 'record') {
      setAdding(widget);
      setLibrary(false);
      return;
    }
    setDraft([...items, widget]);
    setRemoved(removed.filter((r) => r.widget.kind !== widget.kind));
    setLibrary(false);
    requestAnimationFrame(() => grid.current?.lastElementChild?.scrollIntoView?.({ block: 'nearest' }));
  }
  function restore() {
    setDraft(defaultWidgets());
    setRemoved([]);
    setLibrary(false);
  }
  function undo() {
    const last = removed.at(-1);
    if (!last) return;
    const next = items.slice();
    next.splice(last.index, 0, last.widget);
    setDraft(next);
    setRemoved(removed.slice(0, -1));
  }
  function move(from: number, to: number) {
    setDraft(moveWidget(items, from, to));
    setDrag(undefined);
    setOver(undefined);
  }
  return (
    <div className="lp-wrap" inert={busy}>
      <header className="lp-hero">
        <div className="dateblock">
          <h1>
            {date.month}
            <span>月</span>
            {date.day}
            <span>日</span>
          </h1>
          <div className="weekday">
            <b>{date.weekday}</b>
            <small>{date.year} 年</small>
          </div>
        </div>
        <div className="lp-actions">
          {draft ? (
            <>
              <button className="lp-pill" aria-expanded={library} onClick={() => setLibrary(!library)}>
                <Plus className="lp-i" />
                添加组件
              </button>
              <button className="lp-pill" onClick={resetEditor}>
                取消
              </button>
              <button className="lp-pill lp-primary" onClick={() => void save()}>
                <Check className="lp-i" />
                完成
              </button>
            </>
          ) : (
            <button className="lp-pill" disabled={!layout.data} onClick={() => setDraft(items)}>
              <SlidersHorizontal className="lp-i" />
              编辑首页
            </button>
          )}
        </div>
      </header>
      {error && (
        <p className="lp-error" role="alert">
          {error}
        </p>
      )}
      {!layout.data ? (
        <Loading failed={layout.isError} retry={layout.refetch} />
      ) : (
        <>
          {library && <Library items={items} add={add} close={() => setLibrary(false)} />}
          <div ref={grid} className={'lp-grid ' + columns}>
            {!items.length && (
              <div className="lp-empty">
                <h2>首页还没有小组件</h2>
                <div className="lp-line">
                  <button
                    className="lp-pill"
                    onClick={() => {
                      setDraft(items);
                      setLibrary(true);
                    }}
                  >
                    添加组件
                  </button>
                  <button className="lp-ghost" onClick={restore}>
                    恢复默认布局
                  </button>
                </div>
              </div>
            )}
            {items.map((w, i) => {
              const { icon: Icon, title } = definitions[w.kind];
              const type = w.kind === 'record' ? types.find((t) => t.id === w.config?.typeId) : undefined;
              const name =
                w.kind === 'principle'
                  ? w.source === 'values'
                    ? '个人价值'
                    : '生效承诺'
                  : (type?.name ?? title);
              const cell = cells.get(w.id)!;
              const wide = w.size === 'm';
              const openConfig = () => configure(w.id);
              const action = draft ? (
                <span
                  className="lp-grip"
                  draggable
                  aria-label={'拖动排序' + name}
                  onDragStart={(e) => {
                    e.dataTransfer.setData('text/plain', w.id);
                    e.dataTransfer.effectAllowed = 'move';
                    setDrag(i);
                  }}
                  onDragEnd={() => {
                    setDrag(undefined);
                    setOver(undefined);
                  }}
                >
                  <GripVertical className="lp-i" />
                </span>
              ) : (
                <button
                  className="lp-go"
                  aria-label={'打开' + name}
                  title={'打开' + name}
                  onClick={() => nav.pushTarget(target(w, today))}
                >
                  <ArrowUpRight className="lp-i" />
                </button>
              );
              return (
                <section
                  key={w.id}
                  data-size={w.size}
                  data-key={w.kind}
                  data-tall={cell.tall}
                  style={{ gridArea: cell.area }}
                  aria-label={name}
                  className={'lp-box' + (drag !== undefined && over === i && drag !== i ? ' target' : '')}
                  onDragOver={(e) => {
                    if (draft && drag !== undefined) {
                      e.preventDefault();
                      setOver(i);
                    }
                  }}
                  onDrop={(e) => {
                    if (draft && drag !== undefined) {
                      e.preventDefault();
                      move(drag, i);
                    }
                  }}
                >
                  {w.kind === 'activity' ? (
                    <ActivityCard today={today} key={today} action={action} />
                  ) : (
                    <>
                      <header>
                        <h2>
                          <Icon className="lp-i" />
                          <span>{name}</span>
                        </h2>
                        {action}
                      </header>
                      <div className="lp-body">
                        {w.kind === 'diary' && <DiaryCard wide={wide} today={today} />}
                        {w.kind === 'mood' && <MoodCard wide={wide} today={today} />}
                        {w.kind === 'principle' && (
                          <PrincipleCard wide={wide} source={w.source} instance={instance} />
                        )}
                        {w.kind === 'record' &&
                          (records.data ? (
                            <RecordCard
                              config={w.config}
                              type={type}
                              entries={records.data.entries}
                              wide={wide}
                              today={today}
                              configure={openConfig}
                            />
                          ) : (
                            <Loading failed={records.isError} retry={records.refetch} />
                          ))}
                      </div>
                    </>
                  )}
                  {draft && (
                    <Toolbar
                      widget={w}
                      name={name}
                      index={i}
                      count={items.length}
                      update={update}
                      move={(to) => move(i, to)}
                      remove={() => {
                        setRemoved([...removed, { widget: w, index: i }]);
                        setDraft(items.filter((a) => a.id !== w.id));
                      }}
                      configure={openConfig}
                    />
                  )}
                </section>
              );
            })}
          </div>
          {draft && (
            <div className="lp-foot">
              {!!removed.length && (
                <button className="lp-ghost" onClick={undo}>
                  <Undo2 className="lp-i" />
                  撤销移除
                </button>
              )}
              {!!items.length && (
                <button className="lp-ghost" onClick={restore}>
                  <RotateCcw className="lp-i" />
                  恢复默认布局
                </button>
              )}
            </div>
          )}
          {configuring?.kind === 'record' && (
            <RecordSettings
              types={types}
              initial={configuring.config}
              loading={records.isPending}
              failed={records.isError}
              retry={records.refetch}
              close={() => {
                setAdding(undefined);
                configure(undefined);
              }}
              apply={(config) => {
                if (adding) {
                  setDraft([...items, { ...adding, config }]);
                  setAdding(undefined);
                  requestAnimationFrame(() =>
                    grid.current?.lastElementChild?.scrollIntoView?.({ block: 'nearest' }),
                  );
                } else update({ ...configuring, config });
                configure(undefined);
              }}
            />
          )}
        </>
      )}
    </div>
  );
}

export default function HomePage({ nav }: PageComponentProps<'home.canvas'>) {
  const instance = useBackendStatusStore((s) => s.status.instanceId);
  const phase = useDayPhase();
  return (
    <main className="lp-home" aria-label="首页" data-phase={phase}>
      <Landscape phase={phase} />
      {instance && <Canvas instance={instance} key={instance} nav={nav} />}
    </main>
  );
}
