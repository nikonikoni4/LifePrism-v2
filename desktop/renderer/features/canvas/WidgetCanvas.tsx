import {
  Component,
  Suspense,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
} from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { ArrowUpRight, Check, GripVertical, Plus, RotateCcw, SlidersHorizontal, Undo2 } from 'lucide-react';
import { widgetSchema } from '@bridge/home';
import {
  WidgetRegistry,
  defaultWidgets,
  type Widget,
  type CanvasTime,
  type WidgetDefinition,
  type CardContent,
} from '@renderer/shared/widgets';
import type { PageNavContext } from '@renderer/shared/navigation';
import { HelpButton } from '@renderer/shared/help/Help';
import { homeAdapter } from '@renderer/platform/homeAdapter';
import { registerQuitFlushHandler } from '@renderer/platform/quitFlushRegistry';
import { Loading } from '@renderer/shared/ui/Summary';
import { Library, Toolbar } from './Editor';
import { arrange, arrangeReport, moveWidget } from './layout';
import './canvas.css';

class TileBoundary extends Component<{ children: ReactNode; fallback: ReactNode }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() {
    return { failed: true };
  }
  render() {
    return this.state.failed ? this.props.fallback : this.props.children;
  }
}

function useLeaveGuard(dirty: boolean, busy: boolean, label: string) {
  useEffect(() => {
    if (!dirty && !busy) return;
    function leave(e: Event) {
      if (busy || !window.confirm(label + '布局尚未保存。放弃更改并离开？')) e.preventDefault();
    }
    const dispose = registerQuitFlushHandler(async () => ({
      ok: !busy && window.confirm(label + '布局尚未保存。放弃更改并退出？'),
      reason: '请先处理' + label + '布局的更改',
    }));
    window.addEventListener('lifeprism-before-navigation', leave);
    return () => {
      dispose();
      window.removeEventListener('lifeprism-before-navigation', leave);
    };
  }, [busy, dirty, label]);
}

export function WidgetCanvas({
  instance,
  nav,
  time,
  header,
  above,
}: {
  instance: string;
  nav: PageNavContext;
  time: CanvasTime;
  header: (editing: boolean) => ReactNode;
  above?: ReactNode;
}) {
  const { view } = time;
  const registry = useContext(WidgetRegistry);
  const definitions = [...registry.values()].filter((def) => def.views[view]);
  const label = view === 'home' ? '首页' : '回顾';
  const defaults = () => defaultWidgets(definitions, view);
  const wrap = useRef<HTMLDivElement>(null);
  const grid = useRef<HTMLDivElement>(null);
  const [width, setWidth] = useState(0);
  const client = useQueryClient();
  const queryKey = useMemo(() => ['canvas', instance, view] as const, [instance, view]);
  const layout = useQuery({
    queryKey,
    queryFn: async () => (await homeAdapter.load(instance, view))?.widgets ?? defaults(),
    staleTime: Infinity,
  });
  const [draft, setDraft] = useState<Widget[] | null>(null);
  const [removed, setRemoved] = useState<{ widget: Widget; index: number }[]>([]);
  const [library, setLibrary] = useState(false);
  const [configId, configure] = useState<string>();
  const [adding, setAdding] = useState<Widget>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [drag, setDrag] = useState<number>();
  const [over, setOver] = useState<number>();
  const pendingPruneFlush = useRef(false);
  const draftRef = useRef<Widget[] | null>(null);
  draftRef.current = draft;
  const items = draft ?? layout.data ?? [];
  const { cells, columns } = view === 'home' ? arrange(items, width) : arrangeReport(items, width);
  const configuring = adding ?? items.find((w) => w.id === configId);
  const Settings = configuring && registry.get(configuring.kind)?.settings;
  useLeaveGuard(!!draft && JSON.stringify(draft) !== JSON.stringify(layout.data), busy, label);

  const pruneWidget = useCallback(
    (id: string) => {
      if (draftRef.current) {
        setDraft((prev) => (prev ? prev.filter((item) => item.id !== id) : prev));
        return;
      }
      const current = client.getQueryData<Widget[]>(queryKey);
      if (!current || !current.some((item) => item.id === id)) return;
      const next = current.filter((item) => item.id !== id);
      client.setQueryData(queryKey, next);
      if (!pendingPruneFlush.current) {
        pendingPruneFlush.current = true;
        queueMicrotask(() => {
          pendingPruneFlush.current = false;
          if (draftRef.current) return;
          const latest = client.getQueryData<Widget[]>(queryKey);
          if (!latest) return;
          void homeAdapter.save(instance, { version: 1, widgets: latest }, view).catch(() => {});
        });
      }
    },
    [client, instance, queryKey, view],
  );

  // The report toolbar stays in view while the library is inserted at the top.
  useLayoutEffect(() => {
    if (library) wrap.current?.scrollIntoView?.({ block: 'start' });
  }, [library]);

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
    setAdding(undefined);
  }
  async function save() {
    if (!draft || busy) return;
    setBusy(true);
    try {
      await homeAdapter.save(instance, { version: 1, widgets: draft }, view);
      client.setQueryData(queryKey, draft);
      resetEditor();
    } catch {
      setError('未能保存' + label + '布局，更改已保留，请重试。');
    } finally {
      setBusy(false);
    }
  }
  function update(widget: Widget) {
    setDraft(items.map((w) => (w.id === widget.id ? widget : w)));
  }
  function add(widget: Widget, def: WidgetDefinition) {
    if (def.configureOnAdd) {
      setAdding(widget);
      setLibrary(false);
      return;
    }
    append(widget);
  }
  function append(widget: Widget) {
    setDraft([...items, widget]);
    if (!registry.get(widget.kind)?.repeatable)
      setRemoved(removed.filter((r) => r.widget.kind !== widget.kind));
    setLibrary(false);
    requestAnimationFrame(() => grid.current?.lastElementChild?.scrollIntoView?.({ block: 'nearest' }));
  }
  function restore() {
    setDraft(defaults());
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
    <div className="lp-wrap" ref={wrap} inert={busy}>
      <header className="lp-hero">
        {header(!!draft)}
        <div className="lp-actions">
          {!draft && <HelpButton slot={view === 'home' ? 'page:home.canvas' : 'page:report.view'} />}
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
              编辑{label}
            </button>
          )}
        </div>
      </header>
      {!draft && above}
      {error && (
        <p className="lp-error" role="alert">
          {error}
        </p>
      )}
      {!layout.data ? (
        <Loading failed={layout.isError} retry={layout.refetch} />
      ) : (
        <>
          {library && (
            <Library
              definitions={definitions}
              view={view}
              items={items}
              add={add}
              close={() => setLibrary(false)}
            />
          )}
          <div ref={grid} className={(view === 'home' ? 'lp-grid ' : 'rp-grid ') + columns}>
            {!items.length && (
              <div className="lp-empty">
                <h2>{label}还没有小组件</h2>
                <div className="lp-line">
                  {!draft && (
                    <button
                      className="lp-pill"
                      onClick={() => {
                        setDraft(items);
                        setLibrary(true);
                      }}
                    >
                      添加组件
                    </button>
                  )}
                  <button className="lp-ghost" onClick={restore}>
                    恢复默认布局
                  </button>
                </div>
              </div>
            )}
            {items.map((w, i) => {
              const def = registry.get(w.kind);
              const Card = def?.component;
              const cell = cells.get(w.id)!;
              const openConfig = () => configure(w.id);
              function frame({
                name = def?.title ?? w.kind,
                icon: CustomIcon,
                badge,
                accentColor,
                cover,
                target,
                children,
                tools,
                extra,
                header: customHeader,
              }: CardContent) {
                const HeaderIcon = CustomIcon ?? def?.icon;
                const safeAccent =
                  accentColor && /^#[0-9a-fA-F]{6}$/.test(accentColor) ? accentColor : undefined;
                const boxStyle = {
                  gridArea: cell.area,
                  ...(safeAccent ? { '--lp-mark': safeAccent } : {}),
                } as CSSProperties;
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
                  target && (
                    <button
                      className="lp-go"
                      aria-label={'打开' + name}
                      title={'打开' + name}
                      onClick={() => nav.pushTarget(target)}
                    >
                      <ArrowUpRight className="lp-i" />
                    </button>
                  )
                );
                return (
                  <section
                    key={w.id}
                    data-size={w.size}
                    data-key={w.kind}
                    data-tall={cell.tall}
                    data-cover={cover ? 'true' : undefined}
                    data-accent={safeAccent ? 'custom' : undefined}
                    style={boxStyle}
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
                    {customHeader ? (
                      customHeader(action)
                    ) : (
                      <header>
                        <h2>
                          {HeaderIcon && <HeaderIcon className="lp-i" />}
                          <span className="lp-title">{name}</span>
                          {badge}
                        </h2>
                        {!draft && extra}
                        {action}
                      </header>
                    )}
                    <div className="lp-body" inert={!!draft}>
                      {children}
                    </div>
                    {draft && (
                      <Toolbar
                        widget={w}
                        name={name}
                        index={i}
                        count={items.length}
                        sizes={def?.sizes ?? []}
                        resize={(size) => update(widgetSchema.parse({ ...w, size }))}
                        move={(to) => move(i, to)}
                        remove={() => {
                          setRemoved([...removed, { widget: w, index: i }]);
                          setDraft(items.filter((item) => item.id !== w.id));
                        }}
                      >
                        {tools}
                      </Toolbar>
                    )}
                  </section>
                );
              }
              const fallback = frame({ children: <p className="lp-sub">组件暂不可用，已保留原配置</p> });
              if (!def?.views[view] || !Card || !def.sizes.includes(w.size)) return fallback;
              return (
                <TileBoundary key={w.id + ':' + time.date} fallback={fallback}>
                  <Suspense fallback={frame({ children: '正在加载…' })}>
                    <Card
                      {...time}
                      instance={instance}
                      nav={nav}
                      widget={w}
                      frame={frame}
                      editing={!!draft}
                      update={update}
                      prune={() => pruneWidget(w.id)}
                      configure={openConfig}
                    />
                  </Suspense>
                </TileBoundary>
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
          {Settings && configuring && (
            <Settings
              key={configuring.id}
              instance={instance}
              widget={configuring}
              close={() => {
                setAdding(undefined);
                configure(undefined);
              }}
              apply={(next) => {
                if (adding) append(next);
                else update(next);
                setAdding(undefined);
                configure(undefined);
              }}
            />
          )}
        </>
      )}
    </div>
  );
}
