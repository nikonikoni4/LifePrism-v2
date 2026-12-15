import React, { useMemo } from 'react';
import { BookOpen, Compass, PenLine } from 'lucide-react';
import type { DiaryEntryDto } from '@bridge/types';
import {
  calculateStreakStats,
  deriveDiaryDisplayTitle,
  formatChineseDate,
  useAllDiaries,
} from '@renderer/features/diary';
import { getTodayLocalDateKey, type PageComponentProps } from '@renderer/shared/navigation';

export const HomePage: React.FC<PageComponentProps<'home.canvas'>> = ({ nav }) => {
  const todayKey = useMemo(() => getTodayLocalDateKey(), []);
  const todayInfo = useMemo(() => formatChineseDate(todayKey), [todayKey]);
  const diariesQuery = useAllDiaries();

  const entriesByDate = useMemo(() => {
    const map: Record<string, DiaryEntryDto> = {};
    for (const item of diariesQuery.data ?? []) {
      map[item.date] = item;
    }
    return map;
  }, [diariesQuery.data]);

  const todayEntry = entriesByDate[todayKey];
  const stats = useMemo(
    () => calculateStreakStats(entriesByDate, todayKey),
    [entriesByDate, todayKey],
  );

  return (
    <div className="h-full w-full overflow-y-auto bg-[#F8FAFC] text-[#172437] p-8 sm:p-12">
      <div className="max-w-4xl mx-auto space-y-6">
        <header className="space-y-1">
          <div className="text-xs uppercase tracking-[0.2em] text-[#526176]">LifePrism · Home</div>
          <h1 className="text-2xl font-semibold tracking-tight">
            {todayInfo.fullLabel} · {todayInfo.weekday}
          </h1>
          <p className="text-xs text-[#526176]">
            将鼠标移至窗口顶部边缘可唤出悬浮 Dock 切换空间；点击下方卡片可验证带日期参数的跨空间直达与返回。
          </p>
        </header>

        <div className="grid grid-cols-1 md:grid-cols-2 gap-4">
          {/* Quick Capture Card */}
          <section className="rounded-xl border border-[#DCE3EC] bg-white p-5 space-y-4">
            <div className="flex items-center justify-between">
              <h2 className="text-sm font-semibold">快速入口</h2>
              <span className="text-xs text-[#526176]">首页小组件预览</span>
            </div>
            <div className="flex flex-wrap gap-2.5">
              <button
                type="button"
                onClick={() =>
                  nav.pushTarget({
                    targetId: 'diary.day',
                    params: { date: todayKey, initialMode: 'edit' },
                  })
                }
                className="inline-flex items-center gap-1.5 text-xs px-3.5 py-2 rounded-lg bg-[#2056A8] text-white hover:bg-[#19458A] cursor-pointer"
              >
                <PenLine className="w-3.5 h-3.5" />
                <span>写今日日记</span>
              </button>
              <button
                type="button"
                onClick={() => nav.selectSpace('mindspace')}
                className="inline-flex items-center gap-1.5 text-xs px-3.5 py-2 rounded-lg border border-[#DCE3EC] bg-[#F8FAFC] text-[#172437] hover:bg-[#EEF2F7] cursor-pointer"
              >
                <Compass className="w-3.5 h-3.5" />
                <span>进入心灵空间</span>
              </button>
            </div>
          </section>

          {/* Today Diary Status Card (live data via features/diary public API) */}
          <section className="rounded-xl border border-[#DCE3EC] bg-white p-5 space-y-3">
            <div className="flex items-center justify-between">
              <h2 className="text-sm font-semibold flex items-center gap-1.5">
                <BookOpen className="w-4 h-4 text-[#8A6734]" />
                <span>今日日记</span>
              </h2>
              <span className="text-xs font-medium text-[#2D6A4F] tabular-nums">
                连续 {stats.currentStreak} 天
              </span>
            </div>
            {todayEntry ? (
              <div className="space-y-1.5">
                <div className="text-sm font-medium text-[#2E2923]">
                  {deriveDiaryDisplayTitle(todayEntry.content_md, todayKey)}
                </div>
                <p className="text-xs text-[#526176] tabular-nums">
                  已写 {todayEntry.word_count} 字 · 累计 {stats.totalEntries} 篇日记
                </p>
              </div>
            ) : (
              <p className="text-xs text-[#526176]">
                今日尚未记录 · 累计 {stats.totalEntries} 篇，最长连续 {stats.longestStreak} 天
              </p>
            )}
            <button
              type="button"
              onClick={() =>
                nav.pushTarget({
                  targetId: 'diary.day',
                  params: { date: todayKey, initialMode: todayEntry ? 'read' : 'edit' },
                })
              }
              className="text-xs text-[#2056A8] hover:underline cursor-pointer"
            >
              打开今日日记 →
            </button>
          </section>
        </div>
      </div>
    </div>
  );
};

export default HomePage;
