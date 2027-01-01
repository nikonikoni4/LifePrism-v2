import { lazy, Suspense, useMemo, useState, type KeyboardEvent } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Calendar, ChevronLeft, ChevronRight, Clock, Monitor, RefreshCw, Smartphone } from 'lucide-react';
import { useFollowTodayDate } from '@renderer/shared/time';
import { formatDuration, message, parseLocalDate, useCategories, useDay } from './data';
import { asLog } from './timelineModel';
import { dayStats, historyDays, loadTrend, shiftDay } from './dashboardData';

const Overview = lazy(() => import('./Overview').then((m) => ({ default: m.Overview })));
const blue = '#5B8FF9';
const orange = '#FA8C16';
const control =
  'flex items-center justify-center gap-2 px-4 py-2.5 bg-white border border-gray-200 rounded-xl text-slate-600 text-sm font-semibold hover:bg-gray-50 hover:border-gray-300 transition-all shadow-sm';

function moveTrendFocus(event: KeyboardEvent<HTMLButtonElement>) {
  if (event.altKey || event.ctrlKey || event.metaKey) return;
  const button = event.currentTarget;
  let next: Element | null | undefined;
  switch (event.key) {
    case 'ArrowLeft':
      next = button.previousElementSibling;
      break;
    case 'ArrowRight':
      next = button.nextElementSibling;
      break;
    case 'Home':
      next = button.parentElement?.firstElementChild;
      break;
    case 'End':
      next = button.parentElement?.lastElementChild;
      break;
    default:
      return;
  }
  event.preventDefault();
  if (next instanceof HTMLButtonElement) next.focus();
}

export function Dashboard({
  classification,
  captureAction,
}: {
  classification: React.ReactNode;
  captureAction: React.ReactNode;
}) {
  const [day, setDay, today] = useFollowTodayDate();
  const [filter, setFilter] = useState('');
  const [focusedDate, setFocusedDate] = useState<string | null>(null);
  const { categories, query } = useCategories();
  const filters = categories.flatMap((c) => [
    c,
    ...c.subcategories.map((sub) => ({ ...sub, name: c.name + ' / ' + sub.name })),
  ]);
  const category = filters.find((c) => c.id === filter);
  const daily = useDay(day);
  const logs = useMemo(() => daily.data?.map(asLog) ?? [], [daily.data]);
  const stats = useMemo(() => dayStats(day, logs, category?.id ?? ''), [day, logs, category?.id]);
  const days = historyDays(day, today);
  const first = days[0]!;
  const through = days.at(-1)!;
  const trend = useQuery({
    queryKey: ['activity', 'trend', first, through],
    queryFn: ({ signal }) => loadTrend(first, through, signal),
    staleTime: 30_000,
  });
  const points = days.map((date) => ({
    date,
    value: date === day && daily.data ? stats.filtered : (trend.data?.[date]?.[category?.id ?? 'total'] ?? 0),
  }));
  const focusedPoint = points.find((point) => point.date === focusedDate);
  const peak = Math.max(...points.map((point) => point.value));
  const queries = [query, daily, trend];
  const busy = queries.some((q) => q.isFetching);
  const refresh = () => queries.forEach((q) => void q.refetch());
  const error = query.error ?? daily.error ?? trend.error;
  const label = parseLocalDate(day).toLocaleDateString('zh-CN', { dateStyle: 'full' });

  return (
    <div className="h-full overflow-y-auto bg-[#F9FAFB] px-6 xl:px-16 py-5 lg:py-7">
      <div className="max-w-7xl mx-auto">
        <h1 className="mb-4 text-2xl font-bold text-slate-900 tracking-tight">概览</h1>
        <section className="bg-white rounded-3xl p-6 lg:p-8 shadow-sm border border-gray-100 mb-8 animate-fade-in w-full">
          <h2 className="text-lg font-semibold text-slate-900">活动摘要</h2>
          <div className="flex items-center gap-2 mt-2 mb-6 font-semibold" style={{ color: blue }}>
            <Clock size={16} />
            {category ? category.name + '时长' : '总活跃时长'}
            <span className="font-mono text-lg font-bold">
              {daily.data ? formatDuration(stats.filtered) : '—'}
            </span>
          </div>
          <div className="flex flex-wrap justify-between items-center gap-4">
            <div className="flex items-center bg-gray-50 p-1 rounded-xl border border-gray-200">
              <button
                aria-label="前一天"
                onClick={() => setDay(shiftDay(day, -1))}
                className="p-2 hover:bg-white hover:shadow-sm rounded-lg text-slate-500"
              >
                <ChevronLeft size={20} />
              </button>
              <label className="px-4 flex items-center justify-center gap-2 border-x border-gray-200/50 mx-1 relative focus-within:ring-2 focus-within:ring-blue-500">
                <Calendar size={18} color={blue} />
                <span className="text-sm font-bold text-slate-700 whitespace-nowrap">{label}</span>
                <input
                  type="date"
                  aria-label="概览日期"
                  className="absolute inset-0 w-full h-full opacity-0 cursor-pointer"
                  value={day}
                  max={today}
                  onClick={(e) => {
                    e.preventDefault();
                    e.currentTarget.showPicker?.();
                  }}
                  onChange={(e) => {
                    if (e.target.value && e.target.validity.valid) setDay(e.target.value);
                  }}
                />
              </label>
              <button
                aria-label="后一天"
                onClick={() => setDay(shiftDay(day, 1))}
                disabled={day >= today}
                className="p-2 hover:bg-white hover:shadow-sm rounded-lg text-slate-500 disabled:opacity-40"
              >
                <ChevronRight size={20} />
              </button>
            </div>
            <div className="flex items-center gap-3">
              <select
                className={control + ' max-w-48'}
                value={category?.id ?? ''}
                aria-label="按分类筛选活动摘要"
                style={{ color: category?.color, borderColor: category?.color }}
                onChange={(e) => setFilter(e.target.value)}
              >
                <option value="">全部分类</option>
                {filters.map((item) => (
                  <option key={item.id} value={item.id}>
                    {item.name}
                  </option>
                ))}
              </select>
              <button className={control} disabled={busy} onClick={refresh}>
                <RefreshCw size={16} className={busy ? 'animate-spin' : ''} />
                刷新
              </button>
              {classification}
            </div>
          </div>
          {error && (
            <p role="alert" className="text-red-600 mb-4">
              {message(error)} <button onClick={refresh}>重试</button>
            </p>
          )}
          {trend.data && peak > 0 && (
            <div className="mt-5 border-t border-slate-100 pt-4">
              <div className="mb-3 flex items-center justify-between gap-2 text-xs text-slate-600">
                <span className="font-semibold">30 天活动趋势</span>
                <span className="tabular-nums">
                  {focusedPoint
                    ? focusedPoint.date + ' · ' + formatDuration(focusedPoint.value)
                    : '最高 ' + formatDuration(peak)}
                </span>
              </div>
              <div
                role="group"
                aria-label="30 天活动趋势"
                className="flex h-20 items-end gap-0.5 sm:gap-1 lg:gap-2"
              >
                {points.map(({ date, value }) => {
                  const selected = date === day;
                  const tip = date + ' · ' + formatDuration(value);
                  return (
                    <button
                      key={date}
                      title={tip}
                      aria-label={tip}
                      aria-pressed={selected}
                      tabIndex={date === (focusedPoint?.date ?? day) ? 0 : -1}
                      onFocus={() => setFocusedDate(date)}
                      onBlur={() => setFocusedDate(null)}
                      onKeyDown={moveTrendFocus}
                      onClick={() => setDay(date)}
                      className="flex h-full min-w-0 flex-1 items-end rounded-sm hover:bg-slate-100 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-700"
                    >
                      <span
                        aria-hidden="true"
                        className={`w-full rounded-t-sm transition-[height] motion-reduce:transition-none ${selected ? 'ring-2 ring-blue-800 ring-offset-1' : ''}`}
                        style={{
                          height: value ? `max(4px, ${(value / peak) * 100}%)` : '2px',
                          backgroundColor: selected ? (category?.color ?? orange) : value ? '#7998bc' : '#cbd5e1',
                        }}
                      />
                    </button>
                  );
                })}
              </div>
              <div className="mt-2 flex justify-between text-xs tabular-nums text-slate-600">
                <span>{first}</span>
                <span>{through === today ? '今天' : through}</span>
              </div>
            </div>
          )}
        </section>
        {daily.isPending || query.isPending ? (
          <p role="status">正在加载活动…</p>
        ) : (
          daily.data &&
          query.data && (
            <div className="flex flex-col gap-8">
              {logs.length ? (
                <Suspense fallback={<p>正在加载图表…</p>}>
                  <Overview
                    key={day}
                    day={day}
                    startHour={0}
                    endHour={24}
                    logs={logs}
                    categories={categories}
                  />
                </Suspense>
              ) : (
                <div className="bg-white rounded-3xl shadow-sm border border-gray-100 p-8 text-center text-slate-600">
                  <Monitor className="mx-auto mb-3 text-slate-400" aria-hidden="true" />
                  <p>当天暂无活动记录</p>
                  {day === today ? (
                    captureAction
                  ) : (
                    <button
                      type="button"
                      onClick={() => setDay(today)}
                      className="mt-2 px-3 py-2 rounded-lg text-sm font-medium text-blue-700 hover:bg-blue-50"
                    >
                      回到今天
                    </button>
                  )}
                </div>
              )}
              {logs.length > 0 && (
                <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
                  <Ranking title="常用应用" items={stats.apps} color={blue} icon={Smartphone} />
                  <Ranking title="常用窗口" items={stats.titles} color={orange} icon={Monitor} />
                </div>
              )}
            </div>
          )
        )}
      </div>
    </div>
  );
}

function Ranking({
  title,
  items,
  icon: Icon,
  color,
}: {
  title: string;
  items: ReturnType<typeof dayStats>['apps'];
  icon: typeof Monitor;
  color: string;
}) {
  return (
    <section className="bg-white rounded-3xl shadow-sm border border-gray-100 p-8 min-w-0">
      <h3 className="text-2xl font-bold text-slate-900 mb-6 flex items-center gap-3">
        <span className="p-2 rounded-xl" style={{ color, backgroundColor: color + '12' }}>
          <Icon size={20} />
        </span>
        {title}
      </h3>
      {!items.length && <p className="text-center text-slate-400 py-8">暂无数据</p>}
      {items.map(({ name, seconds, percent }) => (
        <div key={name} className="mb-5 last:mb-0 group">
          <div className="flex justify-between items-center gap-2 mb-2">
            <div className="flex items-center gap-3 overflow-hidden">
              <span
                className="w-8 h-8 rounded-lg shrink-0 flex items-center justify-center text-xs font-bold border"
                style={{ color, borderColor: color + '33', backgroundColor: color + '1a' }}
              >
                {Array.from(name)[0]}
              </span>
              <div className="flex flex-col min-w-0">
                <span
                  title={name}
                  className="text-base font-semibold text-slate-700 truncate group-hover:text-blue-600"
                >
                  {name}
                </span>
                <span className="text-sm text-slate-400 font-medium">占比 {percent}%</span>
              </div>
            </div>
            <span className="text-sm font-mono whitespace-nowrap font-bold text-slate-600 bg-gray-50 px-2 py-1 rounded-md border border-gray-100">
              {formatDuration(seconds)}
            </span>
          </div>
          <div className="w-full h-2.5 bg-gray-100 rounded-full overflow-hidden">
            <div className="h-full rounded-full" style={{ width: percent + '%', backgroundColor: color }} />
          </div>
        </div>
      ))}
    </section>
  );
}
