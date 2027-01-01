import { useMemo, useState } from 'react';
import { Sunburst } from './Sunburst';
import { ResponsiveContainer, BarChart, Bar, XAxis, Tooltip, YAxis, CartesianGrid } from 'recharts';
import { RotateCcw } from 'lucide-react';
import { formatLocalClock } from '@renderer/shared/time';
import { formatDuration, type TreeItem } from './data';
import { overlap, type ActivityLogItem } from './timelineModel';
import { overviewData, timeBars } from './overviewData';

export function Overview({
  day,
  startHour,
  endHour,
  logs,
  categories,
  select,
}: {
  day: string;
  startHour: number;
  endHour: number;
  logs: ActivityLogItem[];
  categories: TreeItem[];
  select?: (id: string) => void;
}) {
  const fullDay = !select;
  const [focus, setFocus] = useState<string | null>(null);
  const data = useMemo(
    () => overviewData(day, startHour, endHour, logs, categories, !fullDay),
    [day, startHour, endHour, logs, categories, fullDay],
  );
  const { start, end } = data;
  const selected = data.groups
    .flatMap((g) => [g, ...(g.children ?? []), ...(g.children ?? []).flatMap((s) => s.children ?? [])])
    .find((g) => g.id === focus);
  const visible = selected?.entries ?? data.items;
  const groups = selected?.children ?? (selected ? [selected] : data.groups);
  const barKeys = groups.map((g, i) => ({
    key: 'g' + i, id: g.id, label: g.name, color: g.color, duration: formatDuration(g.seconds),
  }));
  const barData = timeBars(groups, start, end, fullDay ? day : undefined);
  const isRoot = !selected;
  const title =
    selected?.name ??
    (fullDay ? '时间概览' : `${formatLocalClock(start)} - ${formatLocalClock(end)}`);
  const subTitle = selected
    ? `「${selected.name}」的时间分布`
    : fullDay
      ? '活动分类与全天时间分布'
      : '时段内的活动分布';
  const total = selected?.seconds ?? data.active;
  const duration = formatDuration(total);
  const [hours, minutes] = duration.split('小时');
  const chartHeight = fullDay ? 'h-[400px]' : 'h-[288px] 2xl:h-[360px]';
  const handleReset = () => setFocus(null);
  return (
    <div
      className={`bg-white rounded-3xl shadow-sm border border-gray-100 ${fullDay ? 'p-8' : 'p-4 2xl:p-8'} flex flex-col transition-all duration-300`}
    >
      <div className="flex justify-between items-center mb-5 flex-wrap gap-3">
        <div className="flex min-w-0 items-center gap-3">
          {!isRoot && (
            <button
              type="button"
              onClick={handleReset}
              className="shrink-0 rounded-xl p-2 text-slate-600 hover:bg-gray-50 focus-visible:outline-blue-700"
              title="返回概览"
              aria-label="返回概览"
            >
              <RotateCcw size={20} />
            </button>
          )}
          <div className="min-w-0 [overflow-wrap:anywhere]">
            <h2 className="text-2xl font-bold text-slate-900 tracking-tight animate-fade-in">{title}</h2>
            <p className="text-slate-500 text-sm mt-1 font-medium">{subTitle}</p>
          </div>
        </div>

        {/* Dynamic Legend */}
        <div className="flex flex-wrap gap-2 bg-gray-50 p-1.5 rounded-xl border border-gray-100 max-w-full">
          {barKeys.map((item) => (
            <button
              type="button"
              onClick={() => setFocus(item.id)}
              title={item.duration}
              disabled={item.id === 'idle' || item.id === selected?.id}
              key={item.key}
              className="flex max-w-full items-center gap-1.5 px-2 py-1.5 bg-white rounded-lg shadow-sm border border-gray-100 enabled:hover:border-blue-300 disabled:cursor-default"
            >
              <div className="w-2.5 h-2.5 shrink-0 rounded-full" style={{ backgroundColor: item.color }}></div>
              <span className="text-xs font-semibold text-slate-700 [overflow-wrap:anywhere]">
                {item.label}
              </span>
            </button>
          ))}
        </div>
      </div>

      <div className="flex flex-col gap-8 ">
        {/* Sunburst Chart */}
        <div
          className={`w-full ${chartHeight} relative flex flex-col items-center justify-center bg-gray-50/50 rounded-2xl border border-dashed border-gray-200 p-4`}
        >
          <div className="w-full h-full relative isolate">
            {/* Center Text */}
            <div className="absolute inset-0 flex flex-col items-center justify-center pointer-events-none z-0">
              <span
                role="img"
                aria-label={title + ' · ' + duration}
                className="flex flex-col text-center text-sm font-bold leading-tight tabular-nums text-slate-800"
                title={duration}
              >
                {minutes ? <><span>{hours}小时</span><span>{minutes}</span></> : duration}
              </span>
            </div>

            {/* Chart */}
            <div className="absolute inset-0 z-10">
              <Sunburst groups={data.groups} focus={focus} onClick={setFocus} />
            </div>
          </div>
        </div>

        {/* Stacked Bar Chart */}
        <div className="w-full h-[200px] pt-2">
          <ResponsiveContainer
            width="100%"
            height="100%"
            minWidth={100}
            minHeight={100}
            initialDimension={{ width: 300, height: 192 }}
          >
            <BarChart data={barData} margin={{ top: 10, right: 4, left: 0, bottom: 0 }} maxBarSize={36}>
              <CartesianGrid vertical={false} stroke="#E2E8F0" strokeDasharray="3 3" />
              <XAxis
                dataKey="timeRange"
                axisLine={false}
                tickLine={false}
                tick={{ fill: '#475569', fontSize: 11, fontWeight: 500 }}
                interval="preserveStartEnd"
                minTickGap={8}
                tickFormatter={(label: string) => fullDay ? label : label.split('-')[0]!}
                dy={10}
              />
              <YAxis
                axisLine={false}
                tickLine={false}
                tick={{ fill: '#475569', fontSize: 11 }}
                width={44}
                tickFormatter={(value: number) => value + '分'}
                tickCount={5}
              />
              <Tooltip
                formatter={(value) => String(value) + ' 分钟'}
                cursor={{ fill: '#F1F5F9' }}
                contentStyle={{ borderRadius: 16, borderColor: '#f1f5f9' }}
              />

              {barKeys.map((barItem, index) => (
                <Bar
                  key={barItem.key}
                  dataKey={barItem.key}
                  name={barItem.label}
                  stackId="a"
                  fill={barItem.color}
                  radius={index === barKeys.length - 1 ? [8, 8, 0, 0] : [0, 0, 0, 0]}
                  animationDuration={800}
                />
              ))}
            </BarChart>
          </ResponsiveContainer>
        </div>
        {select && (
          <div>
            {visible.map((log) => (
              <button
                className="w-full text-left py-2 flex items-center gap-2 border-t border-gray-100 text-xs hover:text-indigo-600"
                key={log.id}
                onClick={() => select(log.id)}
              >
                <span className="font-mono">{formatLocalClock(log.started_at, { seconds: true })}</span>
                <span className="flex-1 truncate" title={log.title}>
                  {log.app} · {log.title}
                </span>
                {formatDuration(overlap(log, start, end))}
              </button>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}
