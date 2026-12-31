import { lazy, Suspense, useMemo, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Calendar, ChevronLeft, ChevronRight, Clock, Monitor, RefreshCw, Smartphone } from 'lucide-react';
import { useFollowTodayDate } from '@renderer/shared/time';
import { bounds, formatDuration, message, parseLocalDate, useCategories, useDay } from './data';
import { asLog } from './timelineModel';
import { dayStats, historyDays, loadTrend, shiftDay } from './dashboardData';

const Overview = lazy(() => import('./Overview').then((m) => ({ default: m.Overview })));
const blue = '#5B8FF9';
const orange = '#FA8C16';
const control =
  'flex items-center justify-center gap-2 px-4 py-2.5 bg-white border border-gray-200 rounded-xl text-slate-600 text-sm font-semibold hover:bg-gray-50 hover:border-gray-300 transition-all shadow-sm';

export function Dashboard({
  classification,
  captureAction,
}: {
  classification: React.ReactNode;
  captureAction: React.ReactNode;
}) {
  const [day, setDay, today] = useFollowTodayDate();
  const [filter, setFilter] = useState('');
  const { categories, query } = useCategories();
  const filters = categories.flatMap((c) => [
    c,
    ...c.subcategories.map((sub) => ({ ...sub, name: c.name + ' / ' + sub.name })),
  ]);
  const category = filters.find((c) => c.id === filter);
  const daily = useDay(day);
  const logs = useMemo(() => daily.data?.map(asLog) ?? [], [daily.data]);
  const stats = useMemo(() => dayStats(day, logs, category?.id ?? ''), [day, logs, category?.id]);
  const days = historyDays(day);
  const first = days[0]!;
  const last = days.at(-1)!;
  const through = last < today ? last : today;
  const trend = useQuery({
    queryKey: ['activity', 'trend', first, through],
    queryFn: ({ signal }) => loadTrend(first, through, signal),
    staleTime: 30_000,
  });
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
          <div className="flex flex-wrap justify-between items-center gap-4 mb-8">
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
          <div className="relative pt-6 border-t border-dashed border-gray-100">
            <div className="h-[80px] flex items-end justify-between gap-1 md:gap-2">
              {days.map((date) => {
                const future = date > today;
                const selected = date === day;
                const value = selected
                  ? stats.filtered
                  : (trend.data?.[date]?.[category?.id ?? 'total'] ?? 0);
                const { start, end } = bounds(date);
                const tip = date + ' · ' + (future ? '尚未到来' : formatDuration(value));
                return (
                  <button
                    key={date}
                    title={tip}
                    aria-label={tip}
                    aria-pressed={selected}
                    disabled={future}
                    onClick={() => setDay(date)}
                    className="flex-1 h-full flex items-end group relative"
                  >
                    <span
                      className={`w-full rounded-t-sm min-h-[4px] relative transition-all duration-300 ${
                        future ? 'border-2 border-dashed border-gray-300' : 'group-hover:opacity-80'
                      }`}
                      style={{
                        height: future ? '40%' : Math.min(100, (value * 100000) / (end - start)) + '%',
                        backgroundColor: future
                          ? undefined
                          : selected
                            ? (category?.color ?? orange)
                            : category
                              ? category.color + '80'
                              : '#e5e7eb',
                      }}
                    >
                      {date === today && (
                        <span className="absolute -top-8 left-1/2 -translate-x-1/2 flex flex-col items-center">
                          <span className="bg-[#FA8C16] text-white text-[10px] font-bold px-2 py-0.5 rounded-full shadow-sm whitespace-nowrap">
                            今天
                          </span>
                          <span className="border-x-4 border-x-transparent border-t-4 border-t-[#FA8C16]" />
                        </span>
                      )}
                    </span>
                  </button>
                );
              })}
            </div>
            <div className="flex justify-between mt-2 px-1 text-[10px] font-bold text-gray-400">
              <span>{first}</span>
              <span>{last}</span>
            </div>
          </div>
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
