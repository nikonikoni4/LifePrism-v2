import React, { useEffect, useMemo, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight } from 'lucide-react';
import type { MoodEntryDto } from '@bridge/types';
import { getMoodStyleByScore, MOOD_COLOR_POINTS } from './moodColor';
import {
  computeChartWindow,
  computeChartX,
  computeMoodTagStats,
  formatShortDateRange,
  isoToLocalDateKey,
  shiftChartAnchor,
  type MoodChartScale,
} from './moodStats';

export interface ActiveChartTagFilter {
  kind: 'words' | 'factors';
  name: string;
}

export interface EmotionChartProps {
  entries: readonly MoodEntryDto[];
  className?: string;
  selectedDate: string;
  selectedEntryId: string | null;
  activeTag: ActiveChartTagFilter | null;
  onSelectEntry: (entryId: string | null, dateIso: string) => void;
  onSelectTag: (tag: ActiveChartTagFilter | null) => void;
}

export const EmotionChart: React.FC<EmotionChartProps> = ({
  entries,
  className = '',
  selectedDate,
  selectedEntryId,
  activeTag,
  onSelectEntry,
  onSelectTag,
}) => {
  const [timeScale, setTimeScale] = useState<MoodChartScale>('month');
  const [anchorDate, setAnchorDate] = useState<Date>(() => new Date());
  const [statsTab, setStatsTab] = useState<'words' | 'factors'>('words');
  const [hoveredEntryId, setHoveredEntryId] = useState<string | null>(null);

  const chartAreaRef = useRef<HTMLDivElement>(null);
  const [dimensions, setDimensions] = useState({ width: 520, height: 260 });

  // Sync window anchor ONLY when user explicitly picks a date outside the current window via DateSelect.
  useEffect(() => {
    if (!selectedDate) return;
    const [y, m, d] = selectedDate.split('-').map(Number);
    if (!y || !m || !d) return;
    const picked = new Date(y, m - 1, d, 12, 0, 0, 0);
    setAnchorDate((prev) => {
      const currentWin = computeChartWindow(timeScale, prev);
      if (picked >= currentWin.startDate && picked <= currentWin.endDate) {
        return prev;
      }
      return picked;
    });
  }, [selectedDate, timeScale]);

  useEffect(() => {
    const el = chartAreaRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    const resizeObserver = new ResizeObserver((list) => {
      const rect = list[0]?.contentRect;
      if (rect && rect.width > 0 && rect.height > 0) {
        setDimensions({ width: Math.round(rect.width), height: Math.round(rect.height) });
      }
    });
    resizeObserver.observe(el);
    return () => resizeObserver.disconnect();
  }, []);

  const timeWindow = useMemo(
    () => computeChartWindow(timeScale, anchorDate),
    [timeScale, anchorDate],
  );

  const windowEntries = useMemo(() => {
    const startMs = timeWindow.startDate.getTime();
    const endMs = timeWindow.endDate.getTime();
    return entries
      .map((entry) => {
        const ts = new Date(entry.occurred_at).getTime();
        return {
          entry,
          ts,
          dateIso: isoToLocalDateKey(entry.occurred_at),
        };
      })
      .filter((item) => !Number.isNaN(item.ts) && item.ts >= startMs && item.ts <= endMs)
      .sort((a, b) => a.ts - b.ts);
  }, [entries, timeWindow]);

  const wordStats = useMemo(
    () => computeMoodTagStats(windowEntries.map((x) => x.entry), 'words'),
    [windowEntries],
  );

  const factorStats = useMemo(
    () => computeMoodTagStats(windowEntries.map((x) => x.entry), 'factors'),
    [windowEntries],
  );

  const activeStats = statsTab === 'words' ? wordStats : factorStats;

  const { width, height } = dimensions;
  const paddingLeft = 36;
  const paddingRight = 24;
  const moodTop = 18;
  const bottomLabelHeight = 28;
  const moodBottom = Math.max(moodTop + 40, height - bottomLabelHeight - 10);
  const moodHeight = moodBottom - moodTop;

  const getMoodY = (score: number) => moodBottom - (score * moodHeight) / 100;

  const hoveredItem = useMemo(
    () => windowEntries.find((item) => item.entry.id === hoveredEntryId) ?? null,
    [windowEntries, hoveredEntryId],
  );

  return (
    <div
      data-testid="mood-chart-panel"
      className={`bg-white/60 backdrop-blur-md rounded-[2.5rem] shadow-xl overflow-hidden border border-white/60 text-slate-800 flex flex-col h-full ${className}`}
    >
      {/* Top Controls (preserving original Mind Space layout) */}
      <div className="p-7 pb-4 flex-shrink-0 bg-white/40 backdrop-blur-sm border-b border-slate-100/50">
        <div className="flex flex-col gap-1.5 mb-5">
          <h1 className="text-2xl font-bold text-slate-900 tracking-tight">Mind Space</h1>
          <div className="flex items-center gap-2 text-[10px] tracking-[0.2em] uppercase font-semibold text-slate-400">
            <span>MOOD</span>
            <span className="w-1 h-1 rounded-full bg-slate-300" />
            <span>JOURNAL</span>
            <span className="w-1 h-1 rounded-full bg-slate-300" />
            <span>BEING</span>
          </div>
        </div>

        <div className="flex items-center justify-between gap-2">
          <div className="flex bg-slate-100/80 p-1 rounded-xl">
            {(
              [
                { id: 'week', label: 'W' },
                { id: 'month', label: 'M' },
                { id: 'year', label: 'Y' },
              ] as const
            ).map((opt) => (
              <button
                key={opt.id}
                type="button"
                onClick={() => setTimeScale(opt.id)}
                className={`px-3 py-1.5 rounded-lg text-[10px] font-bold transition-all cursor-pointer ${
                  timeScale === opt.id
                    ? 'bg-white text-indigo-600 shadow-sm'
                    : 'text-slate-400 hover:text-slate-600'
                }`}
              >
                {opt.label}
              </button>
            ))}
          </div>

          <div className="flex items-center gap-1.5">
            <button
              type="button"
              aria-label="上一周期"
              onClick={() => setAnchorDate((prev) => shiftChartAnchor(prev, timeScale, -1))}
              className="p-1 rounded-lg text-slate-400 hover:text-slate-700 hover:bg-white/70 transition-colors cursor-pointer"
            >
              <ChevronLeft size={14} />
            </button>
            <span className="text-slate-400 text-[10px] font-bold tracking-wide tabular-nums whitespace-nowrap">
              {formatShortDateRange(timeWindow.startDate, timeWindow.endDate)}
            </span>
            <button
              type="button"
              aria-label="下一周期"
              onClick={() => setAnchorDate((prev) => shiftChartAnchor(prev, timeScale, 1))}
              className="p-1 rounded-lg text-slate-400 hover:text-slate-700 hover:bg-white/70 transition-colors cursor-pointer"
            >
              <ChevronRight size={14} />
            </button>
          </div>
        </div>
      </div>

      {/* Scatter Plot Area */}
      <div className="px-3 py-4 relative flex-grow min-h-[190px]" ref={chartAreaRef}>
        <svg
          viewBox={`0 0 ${width} ${height}`}
          className="w-full h-full overflow-visible"
          role="img"
          aria-label="心情变化图表"
        >
          <defs>
            <linearGradient id="lifeprismMoodGradient" x1="0" y1="1" x2="0" y2="0">
              {MOOD_COLOR_POINTS.map((stop) => (
                <stop key={stop.p} offset={`${stop.p}%`} stopColor={stop.color} />
              ))}
            </linearGradient>
            <filter id="lifeprismDotGlow" x="-30%" y="-30%" width="160%" height="160%">
              <feGaussianBlur stdDeviation="2.5" result="blur" />
              <feComposite in="SourceGraphic" in2="blur" operator="over" />
            </filter>
          </defs>

          {/* X Axis Tick Labels */}
          {timeWindow.ticks.map((tick, i) => (
            <text
              key={`${tick.ts}-${i}`}
              x={computeChartX(
                tick.ts,
                timeWindow,
                timeScale,
                width,
                paddingLeft,
                paddingRight,
                false,
              )}
              y={height - 8}
              textAnchor="middle"
              className="text-[10px] fill-slate-400 font-semibold select-none"
            >
              {tick.label}
            </text>
          ))}

          {/* Left Mood Spectrum Range Bar */}
          <rect
            x={paddingLeft - 14}
            y={moodTop}
            width="4"
            height={moodHeight}
            fill="url(#lifeprismMoodGradient)"
            rx="2"
            className="opacity-85"
          />

          {/* Horizontal Grid Lines (0 / 50 / 100) */}
          {[0, 50, 100].map((v) => (
            <line
              key={v}
              x1={paddingLeft}
              y1={getMoodY(v)}
              x2={width - paddingRight}
              y2={getMoodY(v)}
              stroke="#e2e8f0"
              strokeWidth="1"
              strokeDasharray="4 4"
            />
          ))}

          {/* Mood Scatter Dots (zero hover-transform origin bug; exact entry selection) */}
          {windowEntries.map(({ entry, ts, dateIso }) => {
            const isMatch =
              !activeTag ||
              (activeTag.kind === 'words'
                ? entry.mood_words.includes(activeTag.name)
                : entry.factors.includes(activeTag.name));
            const isSelected =
              selectedEntryId === entry.id ||
              (!selectedEntryId && Boolean(selectedDate) && selectedDate === dateIso);
            const isHovered = hoveredEntryId === entry.id;
            const moodStyle = getMoodStyleByScore(entry.score);
            const cx = computeChartX(
              ts,
              timeWindow,
              timeScale,
              width,
              paddingLeft,
              paddingRight,
              true,
            );
            const cy = getMoodY(entry.score);
            const radius = isSelected ? 8.5 : isHovered ? 7.5 : isMatch ? (activeTag ? 6.5 : 5.5) : 3.5;

            return (
              <g key={entry.id}>
                {isSelected && (
                  <circle
                    cx={cx}
                    cy={cy}
                    r={13}
                    fill={moodStyle.color}
                    opacity={0.18}
                    className="pointer-events-none"
                  />
                )}
                <circle
                  data-testid={`mood-scatter-dot-${entry.id}`}
                  cx={cx}
                  cy={cy}
                  r={radius}
                  fill={moodStyle.color}
                  opacity={isSelected || isHovered || isMatch ? 1 : 0.28}
                  stroke="#ffffff"
                  strokeWidth={isSelected ? 3 : 2}
                  filter={isSelected || isMatch ? 'url(#lifeprismDotGlow)' : undefined}
                  className="cursor-pointer transition-[r,opacity] duration-200"
                  role="button"
                  tabIndex={0}
                  aria-label={`${dateIso} 心情 ${entry.score} 分`}
                  onMouseEnter={() => setHoveredEntryId(entry.id)}
                  onMouseLeave={() =>
                    setHoveredEntryId((prev) => (prev === entry.id ? null : prev))
                  }
                  onClick={() => {
                    if (selectedEntryId === entry.id) {
                      onSelectEntry(null, '');
                    } else {
                      onSelectEntry(entry.id, dateIso);
                    }
                  }}
                  onKeyDown={(e) => {
                    if (e.key === 'Enter' || e.key === ' ') {
                      e.preventDefault();
                      if (selectedEntryId === entry.id) {
                        onSelectEntry(null, '');
                      } else {
                        onSelectEntry(entry.id, dateIso);
                      }
                    }
                  }}
                />
              </g>
            );
          })}
        </svg>

        {/* Subtle Floating Hover Tooltip */}
        {hoveredItem && (
          <div className="pointer-events-none absolute top-3 right-5 rounded-2xl bg-white/95 backdrop-blur-md border border-slate-100 shadow-md px-3 py-1.5 text-[11px] text-slate-600 flex items-center gap-2">
            <span
              className="w-2.5 h-2.5 rounded-full shrink-0"
              style={{ backgroundColor: getMoodStyleByScore(hoveredItem.entry.score).color }}
            />
            <span className="font-bold text-slate-800 tabular-score">
              {hoveredItem.entry.score} 分
            </span>
            <span className="text-slate-400">
              {new Date(hoveredItem.entry.occurred_at).toLocaleString('zh-CN', {
                month: 'numeric',
                day: 'numeric',
                hour: '2-digit',
                minute: '2-digit',
              })}
            </span>
            {hoveredItem.entry.mood_words.length > 0 && (
              <span className="text-indigo-600 font-medium">
                {hoveredItem.entry.mood_words.slice(0, 2).join(' · ')}
              </span>
            )}
          </div>
        )}
      </div>

      {/* Bottom Strictly Mood-Internal Tag Statistics (心情词 / 影响因素) */}
      <div className="px-7 py-5 flex-shrink-0 bg-white/40 border-t border-slate-100/50">
        <div className="flex bg-slate-100/80 p-1.5 rounded-2xl mb-3">
          <button
            type="button"
            data-testid="mood-stats-tab-words"
            onClick={() => setStatsTab('words')}
            className={`flex-1 py-2 text-xs font-bold rounded-xl transition-all cursor-pointer ${
              statsTab === 'words'
                ? 'bg-white text-indigo-600 shadow-sm'
                : 'text-slate-400 hover:text-slate-600'
            }`}
          >
            心情词
          </button>
          <button
            type="button"
            data-testid="mood-stats-tab-factors"
            onClick={() => setStatsTab('factors')}
            className={`flex-1 py-2 text-xs font-bold rounded-xl transition-all cursor-pointer ${
              statsTab === 'factors'
                ? 'bg-white text-indigo-600 shadow-sm'
                : 'text-slate-400 hover:text-slate-600'
            }`}
          >
            影响因素
          </button>
        </div>

        <div className="min-h-[72px] max-h-[104px] overflow-y-auto lp-mood-scrollbar pr-1">
          <div className="flex flex-wrap gap-2">
            {activeStats.length > 0 ? (
              activeStats.map((stat) => {
                const isActive =
                  activeTag?.kind === statsTab && activeTag.name === stat.name;
                return (
                  <button
                    key={stat.name}
                    type="button"
                    data-testid={`mood-tag-capsule-${statsTab}-${stat.name}`}
                    onClick={() =>
                      onSelectTag(isActive ? null : { kind: statsTab, name: stat.name })
                    }
                    className={`px-3 py-1.5 rounded-xl flex items-center gap-2 cursor-pointer transition-all border ${
                      isActive
                        ? 'bg-indigo-50 border-indigo-200 shadow-sm'
                        : 'bg-white border-transparent hover:border-indigo-100 hover:shadow-sm'
                    }`}
                  >
                    <span
                      className={`text-xs font-semibold ${
                        isActive ? 'text-indigo-700' : 'text-slate-600'
                      }`}
                    >
                      {stat.name}
                    </span>
                    <span className="text-[10px] font-bold text-slate-500 bg-slate-100 px-1.5 py-0.5 rounded-full tabular-nums">
                      {stat.count}
                    </span>
                  </button>
                );
              })
            ) : (
              <div className="text-center text-xs text-slate-400 py-3 w-full">
                {statsTab === 'words'
                  ? '该时段暂无心情词记录'
                  : '该时段暂无影响因素记录'}
              </div>
            )}
          </div>
        </div>
      </div>
    </div>
  );
};
