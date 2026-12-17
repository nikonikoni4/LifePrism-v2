import { useEffect, useMemo, useRef, useState } from 'react';
import { init, use } from 'echarts/core';
import { SunburstChart } from 'echarts/charts';
import { TooltipComponent } from 'echarts/components';
import { CanvasRenderer } from 'echarts/renderers';
import { ResponsiveContainer, BarChart, Bar, XAxis, Tooltip, YAxis, CartesianGrid } from 'recharts';
import { RotateCcw } from 'lucide-react';
import { clock, formatDuration, type TreeItem } from './data';
import { overlap, type ActivityLogItem } from './timelineModel';
import { overviewData, timeBars, type Segment } from './overviewData';

use([SunburstChart, TooltipComponent, CanvasRenderer]);
type Slice = { id: string; name: string; value: number; itemStyle: { color: string }; children?: Slice[] };
function toSlice(group: Segment): Slice {
  return {
    id: group.id,
    name: group.name,
    value: group.seconds,
    itemStyle: { color: group.color },
    children: group.children?.map(toSlice),
  };
}

function Sunburst({
  groups,
  focus,
  onClick,
}: {
  groups: Segment[];
  focus: string | null;
  onClick: (id: string | null) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const element = ref.current;
    if (!element || !element.clientWidth || !element.clientHeight) return;
    const chart = init(element);
    const observer = new ResizeObserver(() => chart.resize());
    observer.observe(element);
    // Render user-supplied titles as text, never as tooltip HTML.
    chart.setOption({
      tooltip: {
        trigger: 'item',
        renderMode: 'richText',
        formatter: (p: { name: string; value: number }) => p.name + ' · ' + formatDuration(p.value),
      },
      series: [
        {
          type: 'sunburst',
          data: groups.map(toSlice),
          radius: ['15%', '90%'],
          nodeClick: false,
          label: {
            rotate: 'radial',
            minAngle: 10,
            fontSize: 10,
            formatter: ({ name }: { name: string }) => (name.length > 5 ? name.slice(0, 5) + '...' : name),
          },
          itemStyle: { borderRadius: 4, borderWidth: 2, borderColor: '#fff' },
          emphasis: { focus: 'ancestor' },
        },
      ],
    });
    if (focus) chart.dispatchAction({ type: 'sunburstRootToNode', seriesIndex: 0, targetNodeId: focus });
    chart.on('click', (params) => {
      const slice = params.data as Slice | undefined;
      if (slice?.children?.length) onClick(slice.id);
      else if (!slice) onClick(null);
    });
    return () => {
      observer.disconnect();
      chart.dispose();
    };
  }, [groups, focus, onClick]);
  return <div className="w-full h-full" ref={ref} />;
}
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
  const barKeys = groups.map((g, i) => ({ key: 'g' + i, id: g.id, label: g.name, color: g.color }));
  const barData = timeBars(groups, start, end, fullDay ? day : undefined);
  const isRoot = !selected;
  const title =
    selected?.name ??
    (fullDay
      ? '时间概览'
      : clock(new Date(start).toISOString()).slice(0, 5) +
        ' - ' +
        clock(new Date(end).toISOString()).slice(0, 5));
  const subTitle = selected
    ? `「${selected.name}」的时间分布`
    : fullDay
      ? '活动分类与全天时间分布'
      : '时段内的活动分布';
  const total = selected?.seconds ?? data.active;
  const chartHeight = 'h-[400px]';
  const handleReset = () => setFocus(null);
  return (
    <div
      className={`bg-white rounded-3xl shadow-sm border border-gray-100 ${fullDay ? 'p-8' : 'p-4 2xl:p-8'} flex flex-col transition-all duration-300`}
    >
      <div className="flex justify-between items-center mb-8 flex-wrap gap-2">
        <div className="flex items-center gap-3">
          <button
            onClick={handleReset}
            disabled={isRoot}
            className={`p-2 -ml-2 rounded-xl transition-colors ${
              isRoot
                ? 'text-slate-200 cursor-not-allowed'
                : 'hover:bg-gray-50 text-slate-400 hover:text-slate-700'
            }`}
            title="返回概览"
          >
            <RotateCcw size={20} />
          </button>
          <div>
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
              disabled={item.id === 'idle'}
              key={item.key}
              className="flex-shrink-0 flex items-center gap-1.5 px-2 py-1 bg-white rounded-lg shadow-sm border border-gray-100"
            >
              <div className="w-2.5 h-2.5 rounded-full" style={{ backgroundColor: item.color }}></div>
              <span className="text-[10px] font-bold text-slate-600 uppercase tracking-wide whitespace-nowrap">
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
                className="flex flex-col text-center font-bold text-slate-800 font-mono leading-tight"
                title={formatDuration(total)}
              >
                {total < 60
                  ? Math.round(total)
                  : total < 3600
                    ? Math.floor(total / 60)
                    : Number((total / 3600).toFixed(1))}
                <span className="text-[10px]">{total < 60 ? '秒' : total < 3600 ? '分钟' : '小时'}</span>
              </span>
            </div>

            {/* Chart */}
            <div className="absolute inset-0 z-10">
              <Sunburst groups={data.groups} focus={focus} onClick={setFocus} />
            </div>
          </div>

          <p className="absolute bottom-4 text-[10px] text-slate-300 font-medium italic">点击扇区查看明细</p>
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
            <BarChart data={barData} margin={{ top: 10, right: 0, left: -25, bottom: 0 }} barSize={36}>
              <CartesianGrid vertical={false} stroke="#E2E8F0" strokeDasharray="3 3" />
              <XAxis
                dataKey="timeRange"
                axisLine={false}
                tickLine={false}
                tick={{ fill: '#94A3B8', fontSize: 11, fontWeight: 500 }}
                dy={10}
              />
              <YAxis
                axisLine={false}
                tickLine={false}
                tick={{ fill: '#94A3B8', fontSize: 11 }}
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
                <span className="font-mono">{clock(log.started_at)}</span>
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
