import React, { useMemo, useState } from 'react';
import {
  AlertTriangle,
  ArrowLeft,
  ChevronLeft,
  ChevronRight,
  RefreshCw,
  Search,
  X,
} from 'lucide-react';
import type { DiaryEntryDto } from '@bridge/types';
import { useDiarySearch } from './api';
import {
  deriveDiaryDisplayTitle,
  formatChineseDate,
  getHeatmapLevel,
  getMonthCalendarCells,
  getQuarterHeatmapWeeks,
  HEATMAP_LEVEL_LABELS,
  type HeatmapLevel,
  type StreakStats,
} from './diaryStats';

interface HeatmapCalendarSidebarProps {
  entriesByDate: Record<string, DiaryEntryDto>;
  conflictDates: Set<string>;
  selectedDate: string;
  todayKey: string;
  stats: StreakStats;
  mirrorEnabled: boolean;
  reconcilingMirror: boolean;
  backLabel?: string | null;
  onGoBack?: () => void;
  onSelectDate: (dateKey: string) => void;
  onReconcileMirror: () => void;
  onCloseMobile?: () => void;
}

const WEEKDAY_HEADERS = ['一', '二', '三', '四', '五', '六', '日'];

const HEATMAP_CELL_CLASSES: Record<HeatmapLevel, string> = {
  0: 'bg-[#E9E3D6]/75 text-[#6E665B] hover:bg-[#E1D9C8]',
  1: 'bg-[#E3D6BD] text-[#4C4236] hover:bg-[#DAC9AB]',
  2: 'bg-[#D0B98F] text-[#352C21] hover:bg-[#C5AA7A]',
  3: 'bg-[#B38E55] text-[#FAF8F3] hover:bg-[#A37F47]',
  4: 'bg-[#866330] text-[#FAF8F3] hover:bg-[#755526]',
};

const HEATMAP_SWATCH_CLASSES: Record<HeatmapLevel, string> = {
  0: 'bg-[#E9E3D6] border border-[#DBD2C1]',
  1: 'bg-[#E3D6BD]',
  2: 'bg-[#D0B98F]',
  3: 'bg-[#B38E55]',
  4: 'bg-[#866330]',
};

export const HeatmapCalendarSidebar: React.FC<HeatmapCalendarSidebarProps> = ({
  entriesByDate,
  conflictDates,
  selectedDate,
  todayKey,
  stats,
  mirrorEnabled,
  reconcilingMirror,
  backLabel,
  onGoBack,
  onSelectDate,
  onReconcileMirror,
  onCloseMobile,
}) => {
  const initialDate = useMemo(() => {
    const parts = selectedDate.split('-').map(Number);
    return { year: parts[0] ?? 2026, monthIndex: (parts[1] ?? 1) - 1 };
  }, [selectedDate]);

  const [viewYear, setViewYear] = useState(initialDate.year);
  const [viewMonth, setViewMonth] = useState(initialDate.monthIndex);
  const [calendarMode, setCalendarMode] = useState<'month' | 'quarter'>('month');
  const [hoveredDate, setHoveredDate] = useState<string | null>(null);

  const [searchOpen, setSearchOpen] = useState(false);
  const [keyword, setKeyword] = useState('');
  const [startDate, setStartDate] = useState('');
  const [endDate, setEndDate] = useState('');

  const hasSearchFilter = Boolean(keyword.trim() || startDate || endDate);
  const searchQuery = useDiarySearch({
    keyword,
    startDate: startDate || undefined,
    endDate: endDate || undefined,
    enabled: searchOpen && hasSearchFilter,
  });

  const monthCells = useMemo(
    () => getMonthCalendarCells(viewYear, viewMonth),
    [viewYear, viewMonth],
  );
  const quarterWeeks = useMemo(() => getQuarterHeatmapWeeks(todayKey, 12), [todayKey]);

  const recentEntries = useMemo(() => {
    return Object.values(entriesByDate)
      .filter((e) => e.word_count > 0)
      .sort((a, b) => b.date.localeCompare(a.date))
      .slice(0, 12);
  }, [entriesByDate]);

  const inspectedDateKey = hoveredDate || selectedDate;
  const inspectedEntry = entriesByDate[inspectedDateKey];
  const inspectedWords = inspectedEntry?.word_count ?? 0;
  const inspectedLevel = getHeatmapLevel(inspectedWords);
  const inspectedInfo = formatChineseDate(inspectedDateKey);

  const handlePrevMonth = () => {
    if (viewMonth === 0) {
      setViewYear((y) => y - 1);
      setViewMonth(11);
    } else {
      setViewMonth((m) => m - 1);
    }
  };

  const handleNextMonth = () => {
    if (viewMonth === 11) {
      setViewYear((y) => y + 1);
      setViewMonth(0);
    } else {
      setViewMonth((m) => m + 1);
    }
  };

  const handleJumpToday = () => {
    const parts = todayKey.split('-').map(Number);
    setViewYear(parts[0] ?? 2026);
    setViewMonth((parts[1] ?? 1) - 1);
    onSelectDate(todayKey);
  };

  const handlePickDate = (dateKey: string) => {
    const parts = dateKey.split('-').map(Number);
    setViewYear(parts[0] ?? 2026);
    setViewMonth((parts[1] ?? 1) - 1);
    onSelectDate(dateKey);
    onCloseMobile?.();
  };

  return (
    <aside
      aria-label="日记日历与连续写作热力图"
      className="paper-sidebar h-full flex flex-col border-r border-[#E2DAC9] select-none"
    >
      {/* Top Brand, Back Navigation & Utility Actions */}
      <div className="flex items-center justify-between px-5 pt-5 pb-3.5 border-b border-[#E5DEC9]">
        <div className="flex items-center gap-2 min-w-0">
          {backLabel && onGoBack && (
            <button
              type="button"
              onClick={onGoBack}
              title={`返回${backLabel}`}
              aria-label={`返回${backLabel}`}
              className="p-1.5 -ml-1 text-[#7A6B56] hover:text-[#2E2923] hover:bg-[#E5DEC9]/60 rounded transition-colors cursor-pointer shrink-0"
            >
              <ArrowLeft className="w-4 h-4" />
            </button>
          )}
          <div className="flex items-baseline gap-2 min-w-0">
            <span className="font-editorial text-lg font-medium tracking-[0.18em] text-[#2E2923] whitespace-nowrap">
              日记
            </span>
            <span className="font-latin-serif italic text-xs text-[#9A7742] tracking-wider whitespace-nowrap">
              Diary
            </span>
          </div>
        </div>

        <div className="flex items-center gap-1 shrink-0">
          <button
            type="button"
            onClick={() => setSearchOpen((v) => !v)}
            aria-label="搜索日记"
            title="按关键词或时间筛选日记"
            className={`p-1.5 rounded transition-colors cursor-pointer ${
              searchOpen || hasSearchFilter
                ? 'bg-[#E5DCCA] text-[#6B4E22]'
                : 'text-[#7C7366] hover:text-[#2E2923] hover:bg-[#E5DEC9]/60'
            }`}
          >
            <Search className="w-3.5 h-3.5" />
          </button>

          {mirrorEnabled && (
            <button
              type="button"
              disabled={reconcilingMirror}
              onClick={onReconcileMirror}
              aria-label="检查本地 Markdown 镜像"
              title="与本地 .md 目录核对更新"
              className="p-1.5 rounded text-[#7C7366] hover:text-[#2E2923] hover:bg-[#E5DEC9]/60 transition-colors cursor-pointer disabled:opacity-40"
            >
              <RefreshCw className={`w-3.5 h-3.5 ${reconcilingMirror ? 'animate-spin' : ''}`} />
            </button>
          )}

          {onCloseMobile && (
            <button
              type="button"
              onClick={onCloseMobile}
              aria-label="关闭日历侧边栏"
              className="lg:hidden p-1.5 text-[#6B6358] hover:text-[#2E2923] cursor-pointer"
            >
              <X className="w-4 h-4" />
            </button>
          )}
        </div>
      </div>

      {/* Scrollable Inner Rail */}
      <div className="flex-1 overflow-y-auto px-5 py-4 space-y-5">
        {/* Optional Search & Date-Range Drawer */}
        {searchOpen && (
          <section
            aria-label="模块内日记查找"
            className="rounded-lg border border-[#DDD3BF] bg-[#FAF8F3]/85 p-3 space-y-2.5 select-text"
          >
            <div className="flex items-center gap-2 border-b border-[#E7E0D1] pb-1.5">
              <Search className="w-3.5 h-3.5 text-[#9A7742] shrink-0" />
              <input
                type="text"
                value={keyword}
                onChange={(e) => setKeyword(e.target.value)}
                placeholder="搜索日记正文关键词…"
                aria-label="日记搜索关键词"
                className="w-full bg-transparent text-xs text-[#2E2923] placeholder:text-[#A39889] focus:outline-none"
              />
              {hasSearchFilter && (
                <button
                  type="button"
                  onClick={() => {
                    setKeyword('');
                    setStartDate('');
                    setEndDate('');
                  }}
                  className="text-[11px] text-[#8A6734] hover:underline shrink-0 cursor-pointer"
                >
                  清空
                </button>
              )}
            </div>

            <div className="grid grid-cols-2 gap-1.5 text-[11px]">
              <label className="flex flex-col gap-0.5 text-[#8A8072]">
                <span>起始日期</span>
                <input
                  type="date"
                  value={startDate}
                  onChange={(e) => setStartDate(e.target.value)}
                  className="px-1.5 py-1 rounded border border-[#DFD6C5] bg-[#F5F2EA] text-[#2E2923] text-[11px]"
                />
              </label>
              <label className="flex flex-col gap-0.5 text-[#8A8072]">
                <span>截止日期</span>
                <input
                  type="date"
                  value={endDate}
                  onChange={(e) => setEndDate(e.target.value)}
                  className="px-1.5 py-1 rounded border border-[#DFD6C5] bg-[#F5F2EA] text-[#2E2923] text-[11px]"
                />
              </label>
            </div>

            {hasSearchFilter && (
              <div className="pt-1 border-t border-[#ECE5D7] space-y-1 max-h-48 overflow-y-auto">
                {searchQuery.isLoading ? (
                  <p className="text-xs text-[#8A8072] py-2">检索中…</p>
                ) : searchQuery.isError ? (
                  <p className="text-xs text-[#9E4732] py-2">检索失败，请稍后重试</p>
                ) : (searchQuery.data?.length ?? 0) === 0 ? (
                  <p className="text-xs text-[#8A8072] py-2">未找到匹配的日记</p>
                ) : (
                  (searchQuery.data ?? []).map((item) => (
                    <button
                      key={item.date}
                      type="button"
                      onClick={() => handlePickDate(item.date)}
                      className="w-full text-left px-2 py-1.5 rounded hover:bg-[#EDE6D7] transition-colors cursor-pointer"
                    >
                      <div className="flex items-center justify-between text-[11px]">
                        <span className="font-medium text-[#2E2923] tabular-nums">{item.date}</span>
                        <span className="text-[#8A8072] tabular-nums">{item.word_count} 字</span>
                      </div>
                      <p className="text-xs text-[#665D53] truncate mt-0.5">
                        {deriveDiaryDisplayTitle(item.content_md, item.date)}
                      </p>
                    </button>
                  ))
                )}
              </div>
            )}
          </section>
        )}

        {/* Unified Consecutive Writing Streak Emblem */}
        <section
          aria-label="连续编写统计"
          data-testid="streak-panel"
          className="relative flex flex-col items-center text-center py-4 border-b border-[#E5DEC9]"
        >
          <svg
            aria-hidden="true"
            viewBox="0 0 220 130"
            className="absolute inset-0 w-full h-full pointer-events-none opacity-80"
          >
            <circle
              cx="110"
              cy="62"
              r="38"
              fill="rgba(232, 223, 206, 0.35)"
              stroke="#D5C5A9"
              strokeWidth="0.75"
            />
            <circle cx="110" cy="62" r="56" fill="none" stroke="#DFD3BD" strokeWidth="0.75" />
            <circle cx="110" cy="62" r="76" fill="none" stroke="#E7DFCE" strokeWidth="0.6" />
          </svg>

          <p className="relative text-[11px] tracking-[0.22em] text-[#8B8173]">连续编写</p>
          <div className="relative flex items-baseline justify-center gap-1.5 mt-1">
            <span
              data-testid="current-streak-value"
              className="font-editorial text-4xl font-semibold text-[#8A6734] tabular-nums leading-none"
            >
              {stats.currentStreak}
            </span>
            <span className="font-editorial text-sm text-[#7A6B56]">天</span>
          </div>
          <p className="relative text-xs text-[#6B6358] mt-2">
            {stats.isWrittenToday ? '今日已写日记' : '今日尚未写日记'}
          </p>
          <div className="relative flex items-center justify-center flex-wrap gap-x-2 gap-y-1 text-[11.5px] text-[#7D7468] mt-2.5 tabular-nums">
            <span>最长 {stats.longestStreak} 天</span>
            <span aria-hidden="true" className="text-[#C7BCA8]">·</span>
            <span>累计 {stats.totalEntries} 篇</span>
            <span aria-hidden="true" className="text-[#C7BCA8]">·</span>
            <span>{stats.totalWords.toLocaleString('zh-CN')} 字</span>
          </div>
        </section>

        {/* Integrated Heatmap Date Picker */}
        <section aria-label="热力图日期选择器">
          <div className="flex items-center justify-between gap-2 mb-3">
            {calendarMode === 'month' ? (
              <div className="flex items-center gap-1">
                <button
                  type="button"
                  onClick={handlePrevMonth}
                  aria-label="上一个月"
                  className="p-1.5 text-[#6B6358] hover:text-[#2E2923] hover:bg-[#E5DEC9]/60 rounded transition-colors cursor-pointer"
                >
                  <ChevronLeft className="w-4 h-4" />
                </button>
                <span className="font-editorial text-sm font-medium text-[#2E2923] px-1 tabular-nums whitespace-nowrap">
                  {viewYear}年 {viewMonth + 1}月
                </span>
                <button
                  type="button"
                  onClick={handleNextMonth}
                  aria-label="下一个月"
                  className="p-1.5 text-[#6B6358] hover:text-[#2E2923] hover:bg-[#E5DEC9]/60 rounded transition-colors cursor-pointer"
                >
                  <ChevronRight className="w-4 h-4" />
                </button>
              </div>
            ) : (
              <span className="font-editorial text-sm font-medium text-[#2E2923] whitespace-nowrap">
                近十二周日记
              </span>
            )}

            <div className="flex items-center gap-1.5 shrink-0">
              <button
                type="button"
                onClick={handleJumpToday}
                className="text-xs text-[#8A6734] hover:text-[#664A21] px-2 py-1 transition-colors whitespace-nowrap cursor-pointer"
              >
                今天
              </button>
              <div
                role="tablist"
                aria-label="日历视图切换"
                className="flex items-center bg-[#E7E0D1] p-0.5 rounded"
              >
                <button
                  type="button"
                  role="tab"
                  aria-selected={calendarMode === 'month'}
                  onClick={() => setCalendarMode('month')}
                  className={`px-2 py-0.5 text-[11px] rounded-sm transition-colors whitespace-nowrap cursor-pointer ${
                    calendarMode === 'month'
                      ? 'bg-[#F8F5EE] text-[#2E2923] font-medium'
                      : 'text-[#756C60] hover:text-[#2E2923]'
                  }`}
                >
                  月历
                </button>
                <button
                  type="button"
                  role="tab"
                  aria-selected={calendarMode === 'quarter'}
                  onClick={() => setCalendarMode('quarter')}
                  className={`px-2 py-0.5 text-[11px] rounded-sm transition-colors whitespace-nowrap cursor-pointer ${
                    calendarMode === 'quarter'
                      ? 'bg-[#F8F5EE] text-[#2E2923] font-medium'
                      : 'text-[#756C60] hover:text-[#2E2923]'
                  }`}
                >
                  热力
                </button>
              </div>
            </div>
          </div>

          {calendarMode === 'month' ? (
            <div>
              <div className="grid grid-cols-7 gap-1.5 mb-1.5">
                {WEEKDAY_HEADERS.map((wd) => (
                  <div key={wd} className="text-center text-[11px] text-[#8E8577] py-1">
                    {wd}
                  </div>
                ))}
              </div>
              <div
                data-testid="month-heatmap-grid"
                className="grid grid-cols-7 gap-1.5"
                onMouseLeave={() => setHoveredDate(null)}
              >
                {monthCells.map((cell) => {
                  const entry = entriesByDate[cell.dateKey];
                  const words = entry?.word_count ?? 0;
                  const level = getHeatmapLevel(words);
                  const isSelected = cell.dateKey === selectedDate;
                  const isToday = cell.dateKey === todayKey;
                  const isInStreak = stats.activeStreakDates.has(cell.dateKey);
                  const hasConflict = conflictDates.has(cell.dateKey);
                  const dateInfo = formatChineseDate(cell.dateKey);

                  return (
                    <button
                      key={cell.dateKey}
                      type="button"
                      data-date={cell.dateKey}
                      data-level={level}
                      aria-pressed={isSelected}
                      aria-label={`${dateInfo.fullLabel}，${words > 0 ? `${words}字` : '未记录'}${isToday ? '，今天' : ''}${hasConflict ? '，存在冲突副本' : ''}`}
                      onClick={() => handlePickDate(cell.dateKey)}
                      onMouseEnter={() => setHoveredDate(cell.dateKey)}
                      onFocus={() => setHoveredDate(cell.dateKey)}
                      className={[
                        'relative aspect-square rounded-[4px] flex flex-col items-center justify-center text-xs tabular-nums transition-all duration-150 cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[#8A6734]',
                        HEATMAP_CELL_CLASSES[level],
                        !cell.inCurrentMonth ? 'opacity-40' : '',
                        isSelected
                          ? 'ring-[1.5px] ring-[#2E2923] ring-offset-2 ring-offset-[#F0ECE2] font-semibold z-10'
                          : '',
                      ].join(' ')}
                    >
                      <span className="leading-none">{cell.day}</span>
                      {hasConflict && (
                        <span
                          aria-hidden="true"
                          className="absolute top-0.5 right-0.5 w-1.5 h-1.5 rounded-full bg-[#B5422C]"
                        />
                      )}
                      {isToday ? (
                        <span
                          aria-hidden="true"
                          className={`mt-1 w-1 h-1 rounded-full ${
                            level >= 3 ? 'bg-[#FAF8F3]' : 'bg-[#8A6734]'
                          }`}
                        />
                      ) : isInStreak ? (
                        <span
                          aria-hidden="true"
                          className={`mt-1 w-2.5 h-[1.5px] ${
                            level >= 3 ? 'bg-[#FAF8F3]/75' : 'bg-[#8A6734]/65'
                          }`}
                        />
                      ) : null}
                    </button>
                  );
                })}
              </div>
            </div>
          ) : (
            <div
              data-testid="quarter-heatmap-grid"
              className="py-1"
              onMouseLeave={() => setHoveredDate(null)}
            >
              <div className="flex gap-1.5">
                <div className="flex flex-col justify-between text-[10px] text-[#968C7E] py-0.5 pr-0.5">
                  <span>一</span>
                  <span>四</span>
                  <span>日</span>
                </div>
                <div className="flex-1 grid grid-cols-12 gap-1">
                  {quarterWeeks.map((week, wIdx) => (
                    <div key={wIdx} className="flex flex-col gap-1">
                      {week.map((cell) => {
                        const words = entriesByDate[cell.dateKey]?.word_count ?? 0;
                        const level = getHeatmapLevel(words);
                        const isSelected = cell.dateKey === selectedDate;
                        const dateInfo = formatChineseDate(cell.dateKey);

                        return (
                          <button
                            key={cell.dateKey}
                            type="button"
                            disabled={cell.isFuture}
                            data-date={cell.dateKey}
                            data-level={level}
                            aria-label={`${dateInfo.fullLabel}，${words > 0 ? `${words}字` : '未记录'}`}
                            onClick={() => handlePickDate(cell.dateKey)}
                            onMouseEnter={() => setHoveredDate(cell.dateKey)}
                            onFocus={() => setHoveredDate(cell.dateKey)}
                            className={[
                              'aspect-square w-full rounded-[2px] transition-all duration-150 focus-visible:outline-none focus-visible:ring-1 focus-visible:ring-[#2E2923]',
                              cell.isFuture
                                ? 'bg-[#E9E3D6]/35 cursor-default'
                                : `${HEATMAP_CELL_CLASSES[level]} cursor-pointer`,
                              isSelected
                                ? 'ring-[1.5px] ring-[#2E2923] ring-offset-1 ring-offset-[#F0ECE2]'
                                : '',
                            ].join(' ')}
                          />
                        );
                      })}
                    </div>
                  ))}
                </div>
              </div>
            </div>
          )}

          {/* Inspected Date Readout + Legend */}
          <div className="mt-3.5 pt-3 border-t border-[#E5DEC9] flex items-center justify-between gap-2 text-[11px] text-[#756C60]">
            <div className="truncate tabular-nums">
              <span>{inspectedInfo.shortLabel}</span>
              <span aria-hidden="true" className="mx-1.5 text-[#C5B9A4]">·</span>
              <span className="text-[#4E453B] font-medium">
                {inspectedWords > 0 ? `${inspectedWords} 字` : '未记录'}
              </span>
            </div>

            <div
              className="flex items-center gap-1 shrink-0"
              title={`字数热力深度：${HEATMAP_LEVEL_LABELS[inspectedLevel]}`}
            >
              <span className="text-[10px] text-[#948A7C] mr-0.5">浅</span>
              {([0, 1, 2, 3, 4] as HeatmapLevel[]).map((lvl) => (
                <span
                  key={lvl}
                  title={HEATMAP_LEVEL_LABELS[lvl]}
                  className={`w-2.5 h-2.5 rounded-[2px] ${HEATMAP_SWATCH_CLASSES[lvl]}`}
                />
              ))}
              <span className="text-[10px] text-[#948A7C] ml-0.5">深</span>
            </div>
          </div>
        </section>

        {/* Recent Written Entries */}
        <section aria-label="近期日记索引" className="pt-2 border-t border-[#E5DEC9]">
          <h2 className="text-[11px] tracking-[0.18em] text-[#8B8173] mb-2">近期日记</h2>
          {recentEntries.length === 0 ? (
            <p className="text-xs text-[#948A7C] py-2">尚未写下日记</p>
          ) : (
            <ul className="space-y-0.5">
              {recentEntries.map((entry) => {
                const isSelected = entry.date === selectedDate;
                const dInfo = formatChineseDate(entry.date);
                const hasConflict = conflictDates.has(entry.date);
                return (
                  <li key={entry.date}>
                    <button
                      type="button"
                      onClick={() => handlePickDate(entry.date)}
                      className={`w-full flex items-baseline justify-between gap-2 py-2 px-2.5 rounded text-left transition-colors cursor-pointer ${
                        isSelected
                          ? 'bg-[#E5DCCA]/80 text-[#2A251F]'
                          : 'text-[#5A5247] hover:bg-[#E9E2D3]/60 hover:text-[#2A251F]'
                      }`}
                    >
                      <div className="flex items-baseline gap-2 min-w-0">
                        <span className="text-[11px] text-[#8E8476] tabular-nums shrink-0">
                          {String(dInfo.month).padStart(2, '0')}.{String(dInfo.day).padStart(2, '0')}
                        </span>
                        <span className="font-editorial text-[13px] truncate">
                          {deriveDiaryDisplayTitle(entry.content_md, entry.date)}
                        </span>
                      </div>
                      <div className="flex items-center gap-1.5 shrink-0">
                        {hasConflict && (
                          <AlertTriangle
                            className="w-3 h-3 text-[#B5422C]"
                            aria-label="存在未解决冲突副本"
                          />
                        )}
                        <span className="text-[11px] text-[#948A7C] tabular-nums">
                          {entry.word_count}字
                        </span>
                      </div>
                    </button>
                  </li>
                );
              })}
            </ul>
          )}
        </section>
      </div>
    </aside>
  );
};
