import React, { useMemo, useState } from 'react';
import { CalendarDays } from 'lucide-react';
import { deriveDiaryDisplayTitle, useAllDiaries } from '@renderer/features/diary';
import { type PageComponentProps } from '@renderer/shared/navigation';
import { useFollowTodayDate } from '@renderer/shared/time';

export const ReportPage: React.FC<PageComponentProps<'report.view'>> = ({ params, nav }) => {
  const [period, setPeriod] = useState<'daily' | 'weekly' | 'monthly'>(params.period ?? 'monthly');
  const [pickedDate, setPickedDate] = useFollowTodayDate(params.date);
  const diariesQuery = useAllDiaries();

  const sortedDiaries = useMemo(
    () => [...(diariesQuery.data ?? [])].sort((a, b) => b.date.localeCompare(a.date)),
    [diariesQuery.data],
  );

  return (
    <div className="h-full w-full overflow-y-auto bg-[#FCFAF6] text-[#25221E] p-8 sm:p-12">
      <div className="max-w-4xl mx-auto space-y-6">
        <header className="flex flex-wrap items-center justify-between gap-4 border-b border-[#E5DEC9] pb-4">
          <div>
            <div className="text-xs uppercase tracking-[0.2em] text-[#665D53]">Report · 回顾中心</div>
            <h1 className="text-2xl font-semibold mt-1">跨模块时间回顾（MVP 导航验证壳）</h1>
          </div>

          <div className="flex items-center gap-2">
            {(
              [
                { id: 'daily', label: '日回顾' },
                { id: 'weekly', label: '周回顾' },
                { id: 'monthly', label: '月回顾' },
              ] as const
            ).map((tab) => (
              <button
                key={tab.id}
                type="button"
                onClick={() => {
                  setPeriod(tab.id);
                  nav.replaceTarget({ targetId: 'report.view', params: { period: tab.id, date: pickedDate } });
                }}
                className={`text-xs px-3 py-1.5 rounded-lg border cursor-pointer ${
                  period === tab.id
                    ? 'bg-[#7C462F] text-white border-[#7C462F]'
                    : 'bg-white text-[#665D53] border-[#E2DAC9]'
                }`}
              >
                {tab.label}
              </button>
            ))}
          </div>
        </header>

        {/* Explicit Date Picker Outside Canvas (per 04-路由与状态管理 & 07-小组件与画布) */}
        <section className="rounded-xl border border-[#E2DAC9] bg-white p-5 flex flex-wrap items-center justify-between gap-4">
          <div className="flex items-center gap-3 text-xs">
            <CalendarDays className="w-4 h-4 text-[#7C462F]" />
            <span className="text-[#665D53]">指定回顾日期：</span>
            <input
              type="date"
              value={pickedDate}
              onChange={(e) => setPickedDate(e.target.value)}
              className="px-2.5 py-1 rounded border border-[#DDD4C2] text-xs"
            />
          </div>
          <button
            type="button"
            onClick={() =>
              nav.pushTarget({
                targetId: 'diary.day',
                params: { date: pickedDate },
              })
            }
            className="text-xs px-3.5 py-1.5 rounded-lg bg-[#7C462F] text-white hover:bg-[#663824] cursor-pointer"
          >
            从回顾打开 {pickedDate} 日记 →
          </button>
        </section>

        {/* Saved Diary Entries for Cross-Space Drilldown */}
        <section className="space-y-3">
          <h2 className="text-sm font-semibold">已保存的日记切片（点击可下钻查看并原路返回）</h2>
          {sortedDiaries.length === 0 ? (
            <div className="rounded-xl border border-dashed border-[#DDD4C2] p-8 text-center text-xs text-[#665D53]">
              暂无已保存日记。可前往心灵空间写下第一篇日记后回到此处验证跨空间下钻。
            </div>
          ) : (
            <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
              {sortedDiaries.slice(0, 12).map((entry) => (
                <button
                  key={entry.date}
                  type="button"
                  onClick={() =>
                    nav.pushTarget({
                      targetId: 'diary.day',
                      params: { date: entry.date },
                    })
                  }
                  className="text-left rounded-xl border border-[#E2DAC9] bg-white p-4 hover:border-[#B89B72] transition-colors cursor-pointer space-y-1.5"
                >
                  <div className="flex items-center justify-between text-xs text-[#665D53] tabular-nums">
                    <span className="font-medium text-[#25221E]">{entry.date}</span>
                    <span>{entry.word_count} 字</span>
                  </div>
                  <div className="font-editorial text-sm text-[#2E2923] truncate">
                    {deriveDiaryDisplayTitle(entry.content_md, entry.date)}
                  </div>
                </button>
              ))}
            </div>
          )}
        </section>
      </div>
    </div>
  );
};

export default ReportPage;
