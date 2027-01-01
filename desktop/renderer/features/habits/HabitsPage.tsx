import { useState, useRef, useEffect } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Anchor,
  ArrowUpRight,
  CalendarPlus,
  Check,
  CircleCheckBig,
  LayoutGrid,
  PanelLeftClose,
  PanelLeftOpen,
  Pencil,
  Plus,
  Search,
  Sprout,
  Trash2,
  Waypoints,
} from 'lucide-react';
import { requestHabits } from '@renderer/platform/habitsAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import type { Card, Chain, HabitInput, Snapshot, HabitsCommand } from '@bridge/habits';
import { HabitsDialog, lessons } from './HabitsDialog';
import { Fire, frequency, HabitTile, Heat, Meter, Tabs, Tile, type Panel } from './controls';
import { Panorama } from './Panorama';
import './habits.css';

const pages = [
  ['今日打卡', CircleCheckBig],
  ['习惯管理', LayoutGrid],
  ['方法与链条', Waypoints],
] as const;

function RoundNotice({ card, instance }: { card: Card; instance: string }) {
  const storageKey = ['habit-round', instance, card.id].join('/');
  const round = card.challenge.start;
  const [seen, setSeen] = useState(() => localStorage.getItem(storageKey));
  if (round === card.plan.start || seen === round || card.challenge.status !== 'active') return null;
  return (
    <div className="between preview">
      <span className="clip">
        {card.profile.name} · 上轮已达标，{card.plan.level === 4 ? '维持' : '本轮进入'} Lv.
        {card.challenge.level}
      </span>
      <button
        className="textbtn"
        onClick={() => {
          localStorage.setItem(storageKey, round);
          setSeen(round);
        }}
      >
        知道了
      </button>
    </div>
  );
}

export default function HabitsPage() {
  const instance = useBackendStatusStore((s) => s.status.instanceId);
  return <Workspace key={instance} instance={instance} />;
}
function Workspace({ instance }: { instance: string | null }) {
  const key = ['habits', instance];
  const client = useQueryClient();
  const query = useQuery({
    queryKey: key,
    queryFn: () =>
      requestHabits({ kind: 'list', zone: Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC' }),
    refetchInterval: 30000,
    refetchOnWindowFocus: 'always',
    retry: 1,
  });
  const b = query.data;
  const { refetch } = query;
  useEffect(() => {
    const refresh = () => {
      void refetch();
    };
    window.addEventListener('focus', refresh);
    return () => window.removeEventListener('focus', refresh);
  }, [refetch]);
  const [page, setPage] = useState(0);
  const [tab, setTab] = useState(0);
  const [filter, setFilter] = useState(0);
  const [search, setSearch] = useState('');
  const [extra, setExtra] = useState(false);
  const [selected, setSelected] = useState('');
  const [panel, setPanel] = useState<Panel>();
  const [error, setError] = useState('');
  const [toast, setToast] = useState<{ text: string; undo?: Card; day?: string }>();
  const [fold, setFold] = useState(() => window.innerWidth < 1200);
  const [hidden, setHidden] = useState('');
  const [busy, setBusy] = useState<string[]>([]);
  const locks = useRef(new Set<string>());
  const retries = useRef(new Map<string, HabitsCommand>());
  useEffect(() => {
    const resize = () => setFold(window.innerWidth < 1200);
    window.addEventListener('resize', resize);
    return () => window.removeEventListener('resize', resize);
  }, []);
  useEffect(() => {
    if (!toast) return;
    const timer = setTimeout(() => setToast(undefined), 4500);
    return () => clearTimeout(timer);
  }, [toast]);

  if (!b)
    return (
      <div className="lp-habits">
        <div className="pad">
          {query.isError ? (
            <button className="btn" onClick={() => void query.refetch()}>
              无法加载习惯，点击重试
            </button>
          ) : (
            '正在读取习惯…'
          )}
        </div>
      </div>
    );
  const { today, chains, cards } = b;
  const open = (p: Panel) => {
    setError('');
    setPanel(p);
  };
  const close = () => {
    setError('');
    setPanel(undefined);
  };
  async function write(input: HabitInput, base: Snapshot) {
    const id = input.id ?? 'new';
    if (locks.current.has(id)) return;
    locks.current.add(id);
    setBusy([...locks.current]);
    setError('');
    const intent = { ...input, today: base.today, zone: base.zone, instance_id: base.instance_id };
    const signature = JSON.stringify(intent);
    const cmd: HabitsCommand = retries.current.get(signature) ?? {
      kind: 'write',
      data: { ...intent, request_id: crypto.randomUUID() },
    };
    try {
      const result = await requestHabits(cmd);
      retries.current.delete(signature);
      await client.cancelQueries({ queryKey: key });
      client.setQueryData<Snapshot>(key, (old) =>
        old && old.revision > result.revision ? old : result,
      );
      if (panel) close();
      const card = result.cards.find((v) => v.id === id);
      const checked = input.action === 'check';
      setToast({
        text: checked
          ? '已打卡 · ' + card?.profile.name
          : input.action === 'undo'
            ? '已撤销打卡'
            : '已保存',
        day: base.today,
        undo: checked && card?.done ? card : undefined,
      });
      if (checked && tab === 1)
        requestAnimationFrame(() =>
          document
            .querySelector<HTMLButtonElement>(
              '.lp-habits .check:not(:disabled), .lp-habits .empty button',
            )
            ?.focus(),
        );
    } catch (e) {
      retries.current.set(signature, cmd);
      setError(
        (e instanceof Error ? e.message : '保存失败').split('Error: ').at(-1) +
          '。已请求刷新，请核对后再试。',
      );
      void query.refetch();
    } finally {
      locks.current.delete(id);
      setBusy([...locks.current]);
    }
  }
  const tick = (h: Card) =>
    void write({ id: h.id, revision: h.revision, action: h.done ? 'undo' : 'check' }, b);
  const planned = cards.filter((h) => h.due);
  const done = planned.filter((h) => h.done).length;
  const pct = Math.round((100 * done) / (planned.length || 1));
  const pending = cards.filter((h) => h.challenge.status === 'pending');
  const other = cards.filter((h) => !h.due && h.challenge.status === 'active');
  const chain = chains.find((c) => c.id === selected) ?? chains[0];
  const steps = (c: Chain) => c.steps.flatMap((id) => planned.filter((v) => v.id === id));
  const nodes = chain ? steps(chain) : [];
  const next = nodes.find((h) => !h.done);
  function go(i: number) {
    setPage(i);
    document.getElementById('habit-main')?.scrollTo(0, 0);
  }
  function focusChain(c: Chain) {
    setSelected(c.id);
    go(0);
    requestAnimationFrame(() =>
      document.getElementById('habit-track')?.scrollIntoView({ block: 'nearest' }),
    );
  }
  function locate(h: Card) {
    setTab(0);
    requestAnimationFrame(() => {
      const el = document.getElementById('habit-' + h.id);
      el?.scrollIntoView({ block: 'center' });
      el?.querySelector('button')?.focus();
    });
  }
  const renderCard = (h: Card) => {
    const sequence = chains
      .filter((c) => c.steps.includes(h.id))
      .map(steps)
      .find((s) => s.includes(h));
    const prev = sequence?.[sequence.indexOf(h) - 1];
    const cue = prev
      ? prev.profile.name + '后'
      : chains.find((c) => c.steps.includes(h.id))?.anchor || h.profile.cue;
    return <HabitTile key={h.id} h={h} open={open} busy={busy.includes(h.id)} tick={tick} cue={cue} />;
  };
  const list = planned.filter((h) => !tab || h.done === (tab === 2));
  const rows = cards.filter(
    (h) =>
      (filter === 2 || (h.challenge.status === 'paused') === (filter === 1)) &&
      (h.profile.name + ' ' + h.profile.cue).toLowerCase().includes(search.trim().toLowerCase()),
  );
  const create = (
    <button className="solid" onClick={() => open({ kind: 'edit' })}>
      <Plus size={17} />
      新建习惯
    </button>
  );
  const newChain = (
    <button className="solid" onClick={() => open({ kind: 'chain' })}>
      <Plus size={17} />
      新建链条
    </button>
  );
  return (
    <div className={'lp-habits ' + (fold ? 'fold' : '')}>
      <div id="habit-shell">
        <aside id="habit-rail" aria-label="习惯导航">
          <div className="brand">
            <span className="mark hidefold">
              <Sprout />
            </span>
            <span className="hidefold">习惯</span>
            <button
              className="icon"
              title={fold ? '展开侧栏' : '收起侧栏'}
              aria-expanded={!fold}
              onClick={() => setFold(!fold)}
            >
              {fold ? <PanelLeftOpen size={18} /> : <PanelLeftClose size={18} />}
            </button>
          </div>
          <nav aria-label="习惯页面">
            {pages.map(([name, Icon], i) => (
              <button
                key={name}
                className="nav"
                aria-label={name}
                title={name}
                aria-current={i === page ? 'page' : undefined}
                onClick={() => go(i)}
              >
                <Icon size={19} />
                <span>{name}</span>
                {!i && done < planned.length && (
                  <small className="hidefold">{planned.length - done}</small>
                )}
              </button>
            ))}
          </nav>
          {chains.length > 0 && <div className="railgroup">
            <div className="between railhead">
              我的链条
              <button className="icon" title="新建链条" onClick={() => open({ kind: 'chain' })}>
                <Plus size={17} />
              </button>
            </div>
            {chains.map((c, i) => (
              <button key={c.id} className="railchain" title={c.name} onClick={() => focusChain(c)}>
                <i className="tiny" style={{ background: ['#59ad87', '#d69a5f', '#768fc3'][i % 3] }} />
                <span className="grow clip">{c.name}</span>
                <small>
                  {steps(c).filter((h) => h.done).length}/{steps(c).length}
                </small>
              </button>
            ))}
          </div>}
          <div className="railfoot">
            <div className="hidefold" title={b.zone}>按本机时区打卡</div>
          </div>
        </aside>
        <main id="habit-main">
          <div id="habit-view">
            <header className="between top">
              <div className="row">
                <h1>{pages[page]?.[0]}</h1>
                {page === 0 && (
                  <span className="date">
                    {new Date(today + 'T12:00:00Z').toLocaleDateString('zh-CN', {
                      month: 'long',
                      day: 'numeric',
                      weekday: 'long',
                      timeZone: 'UTC',
                    })}
                  </span>
                )}
              </div>
              <div className="actions">
                {page === 0 && cards.some((h) => h.eligible.length) && (
                  <button
                    className="btn"
                    onClick={() => open({ kind: 'backfill' })}
                  >
                    <CalendarPlus size={16} />
                    补签
                  </button>
                )}
                {page === 2 ? newChain : create}
              </div>
            </header>
            {query.isError && (
              <button className="warning" onClick={() => void query.refetch()}>
                刷新失败，点击重试
              </button>
            )}
            {error && !panel && (
              <button role="alert" className="warning" onClick={() => setError('')}>
                {error} ×
              </button>
            )}
            {page === 0 && (
              <>
                <div className="banner">
                  <Panorama />
                  <div className="score">
                    {planned.length ? (
                      <>
                        <div className="row">
                          <b>
                            {done}
                            <span> / {planned.length}</span>
                          </b>
                          {done === planned.length ? '今日全部完成' : `还剩 ${planned.length - done} 项`}
                          <span className="pct">{pct}%</span>
                        </div>
                        <Meter percent={pct} />
                      </>
                    ) : (
                      cards.length ? '今天没有安排' : '从一个小习惯开始'
                    )}
                  </div>
                </div>
                {cards.map((card) => (
                  <RoundNotice key={card.id} card={card} instance={b.instance_id} />
                ))}
                {pending.length > 0 && hidden !== today && (
                  <div className="between warning">
                    <button onClick={() => open({ kind: 'pending' })}>
                      {pending.length} 项挑战到期，查看与处理
                    </button>
                    <button onClick={() => setHidden(today)}>稍后</button>
                  </div>
                )}
                {next && (
                  <button className="compactcue" onClick={() => locate(next)}>
                    <Waypoints size={16} />
                    <span className="clip">
                      {chain?.name} 下一步 · {next.profile.name}
                    </span>
                  </button>
                )}
                <div className="desk">
                  <section className="panel">
                    <div className="head between">
                      <h2>习惯清单</h2>
                      {planned.length > 0 && <Tabs items={['全部', '待打卡', '已完成']} index={tab} select={setTab} />}
                    </div>
                    <div className="hlist">
                      {list.length ? (
                        list.map(renderCard)
                      ) : (
                        <div className="empty">
                          {!planned.length
                            ? cards.length ? '今天是休息日' : '新建习惯后，在这里打卡'
                            : tab === 1
                              ? '今天的计划都完成了'
                              : '还没有打卡'}
                          {tab !== 0 && planned.length > 0 && (
                            <button className="textbtn" onClick={() => setTab(0)}>
                              查看全部
                            </button>
                          )}
                        </div>
                      )}
                    </div>
                    {other.length > 0 && (
                      <>
                        <div className="note">
                          今日未安排 · {other.length} 项
                          <button className="textbtn" onClick={() => setExtra(!extra)}>
                            {extra ? '收起' : '计划外打卡'}
                          </button>
                        </div>
                        {extra && <div className="hlist">{other.map(renderCard)}</div>}
                      </>
                    )}
                  </section>
                  <div className="side">
                    <section id="habit-track" className="panel">
                      <div className="between">
                        <h2>习惯链条</h2>
                        <button
                          className="icon"
                          title={chain ? '编辑链条' : '新建链条'}
                          onClick={() => open({ kind: 'chain', chain })}
                        >
                          {chain ? <Pencil size={16} /> : <Plus size={16} />}
                        </button>
                      </div>
                      {chain ? (
                        <>
                          <div className="chainhdr">
                            {chains.length > 1 ? (
                              <select
                                aria-label="选择链条"
                                value={chain.id}
                                onChange={(e) => setSelected(e.target.value)}
                              >
                                {chains.map((c) => (
                                  <option key={c.id} value={c.id}>
                                    {c.name}
                                  </option>
                                ))}
                              </select>
                            ) : (
                              <strong className="clip">{chain.name}</strong>
                            )}
                            <small>{!nodes.length ? '今日休息' : !next ? '已完成' : ''}</small>
                          </div>
                          <div>
                            <div className="chainnode cue">
                              <span className="dot">
                                <Anchor size={13} />
                              </span>
                              <strong className="clip">{chain.anchor}</strong>
                              <small>{chain.reminder}</small>
                            </div>
                            {nodes.map((h, i) => (
                              <button
                                key={h.id}
                                className={'chainnode ' + (h.done ? 'hit' : h === next ? 'next' : '')}
                                onClick={() => locate(h)}
                              >
                                <span className="dot">{h.done ? <Check size={14} /> : i + 1}</span>
                                <strong className="clip">{h.profile.name}</strong>
                                {h === next ? (
                                  <span className="nexttag">下一步</span>
                                ) : h.done ? (
                                  <small>已打卡</small>
                                ) : null}
                              </button>
                            ))}
                          </div>
                          {next?.profile.minimum && (
                            <div className="nudge">
                              <Sprout size={17} />
                              {next.profile.minimum}
                            </div>
                          )}
                        </>
                      ) : (
                        <div className="empty">
                          <button className="light" onClick={() => open({ kind: 'lesson', lesson: 0 })}>
                            了解习惯链条
                          </button>
                        </div>
                      )}
                    </section>
                    <section className="panel">
                      <div className="between">
                        <h2>近 12 周打卡</h2>
                        <button
                          className="icon"
                          title="查看近四周完成率"
                          onClick={() => open({ kind: 'stats' })}
                        >
                          <ArrowUpRight size={18} />
                        </button>
                      </div>
                      <Heat
                        heat={b.heat}
                        select={(day) => setToast({ text: day + ' · ' + b.heat[day] + ' 项打卡' })}
                      />
                    </section>
                  </div>
                </div>
              </>
            )}
            {page === 1 && (
              <section className="panel">
                <div className="listbar between">
                  <Tabs index={filter} items={['进行中', '已暂停', '全部']} select={setFilter} />
                  <label className="search">
                    <Search size={16} />
                    <input
                      type="search"
                      placeholder="搜索习惯或触发条件"
                      value={search}
                      onChange={(e) => setSearch(e.target.value)}
                    />
                  </label>
                </div>
                <div className="table title">
                  <span>习惯名称</span>
                  <span>频率</span>
                  <span>等级与达标目标</span>
                  <span>连续打卡</span>
                  <span>操作</span>
                </div>
                {rows.map((h) => {
                  const c = h.challenge;
                  const paused = c.status === 'paused';
                  return (
                    <div className="table" key={h.id}>
                      <button className="identity" onClick={() => open({ kind: 'detail', card: h })}>
                        <Tile icon={h.profile.icon} />
                        <span className="info">
                          <strong className="clip">{h.profile.name}</strong>
                          <small>
                            {paused
                              ? '已暂停'
                              : c.status === 'pending'
                                ? '到期待处理'
                                : h.profile.cue || '进行中'}
                          </small>
                        </span>
                      </button>
                      <span>{frequency(h)}</span>
                      <div>
                        Lv.{c.level} <small>{paused ? '—' : c.count + ' / ' + c.goal + ' 次'}</small>
                        <Meter percent={(100 * c.count) / c.goal} />
                      </div>
                      <div>{paused ? '—' : <Fire h={h} />}</div>
                      <div className="actions">
                        <button className="textbtn" onClick={() => open({ kind: 'edit', card: h })}>
                          编辑
                        </button>
                        <button
                          className="textbtn"
                          disabled={busy.includes(h.id)}
                          onClick={() => {
                            if (paused || window.confirm('暂停后保留历史，恢复时将开启新一轮。'))
                              void write(
                                { id: h.id, revision: h.revision, action: paused ? 'resume' : 'pause' },
                                b,
                              );
                          }}
                        >
                          {paused ? '恢复' : '暂停'}
                        </button>
                        <button
                          className="icon"
                          title="更多操作"
                          onClick={() => open({ kind: 'detail', card: h })}
                        >
                          •••
                        </button>
                      </div>
                    </div>
                  );
                })}
                {!rows.length && <div className="empty">{cards.length ? '没有匹配的习惯' : '还没有习惯'}</div>}
              </section>
            )}
            {page === 2 && (
              <>
                <h2>我的链条</h2>
                <div className="methodRows">
                  {chains.map((c) => (
                    <section className="panel pad" key={c.id}>
                      <div className="between wrap">
                        <h3 className="clip">
                          {c.name} <small>{c.reminder}</small>
                        </h3>
                        <div className="row">
                          <button className="textbtn" onClick={() => focusChain(c)}>
                            在今日查看
                          </button>
                          <button
                            className="icon"
                            title="编辑链条"
                            onClick={() => open({ kind: 'chain', chain: c })}
                          >
                            <Pencil size={16} />
                          </button>
                          <button
                            className="icon warn"
                            title="删除链条"
                            disabled={busy.includes(c.id)}
                            onClick={() => {
                              if (window.confirm('删除链条？习惯和打卡记录都会保留。'))
                                void write(
                                  { action: 'remove_chain', id: c.id, revision: c.revision },
                                  b,
                                );
                            }}
                          >
                            <Trash2 size={16} />
                          </button>
                        </div>
                      </div>
                      <div className="flow">
                        <span>
                          <Anchor size={16} />
                          {c.anchor}
                        </span>
                        {c.steps.map((id) => {
                          const h = cards.find((v) => v.id === id);
                          return (
                            <span key={id}>
                              → {h?.profile.name}{' '}
                              {h?.challenge.status === 'paused' ? '已暂停' : !h?.due ? '今日休息' : ''}
                            </span>
                          );
                        })}
                      </div>
                    </section>
                  ))}
                  {!chains.length && (
                    <div className="panel empty">还没有链条。可以把新习惯接在固定的日常动作之后。</div>
                  )}
                </div>
                <h2>养成方法</h2>
                <div className="methodGrid">
                  {lessons.map(([name, Icon, summary], i) => (
                    <section key={name} className="panel pad">
                      <Icon className="green" />
                      <h3>{name}</h3>
                      <p>{summary}</p>
                      <button className="textbtn" onClick={() => open({ kind: 'lesson', lesson: i })}>
                        了解与应用 <ArrowUpRight size={16} />
                      </button>
                    </section>
                  ))}
                </div>
              </>
            )}
          </div>
        </main>
      </div>
      {panel && (
        <HabitsDialog
          key={panel.kind + (panel.card?.id ?? '')}
          panel={panel}
          current={b}
          open={open}
          close={close}
          write={write}
          busy={busy}
          error={error}
        />
      )}
      {toast && !panel && (
        <div id="habit-toast" role="status">
          {toast.text}
          {toast.undo && toast.day === today && (
            <button
              onClick={() => {
                if (toast.undo) tick(toast.undo);
              }}
            >
              撤销
            </button>
          )}
          <button aria-label="关闭提示" onClick={() => setToast(undefined)}>
            ×
          </button>
        </div>
      )}
    </div>
  );
}
