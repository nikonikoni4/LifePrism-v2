import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Calendar, ChevronDown, ChevronUp, X } from 'lucide-react';
import type { MoodEntryDto } from '@bridge/types';
import { getMoodStyleByScore } from './moodColor';
import { formatLocalDateKey, isoToLocalDateKey } from './moodStats';

export interface DateSelectProps {
  value: string;
  onChange: (date: string) => void;
  className?: string;
  entries?: readonly MoodEntryDto[];
}

const WEEKS = ['日', '一', '二', '三', '四', '五', '六'];

export const DateSelect: React.FC<DateSelectProps> = ({
  value,
  onChange,
  className = '',
  entries = [],
}) => {
  const [isOpen, setIsOpen] = useState(false);
  const containerRef = useRef<HTMLDivElement>(null);

  const [viewDate, setViewDate] = useState<Date>(() => {
    if (value) {
      const [y = 2026, m = 1, d = 1] = value.split('-').map(Number);
      return new Date(y, m - 1, d);
    }
    return new Date();
  });

  useEffect(() => {
    if (isOpen && value) {
      const [y = 2026, m = 1, d = 1] = value.split('-').map(Number);
      setViewDate(new Date(y, m - 1, d));
    }
  }, [isOpen, value]);

  useEffect(() => {
    if (!isOpen) return;
    const handleClickOutside = (event: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(event.target as Node)) {
        setIsOpen(false);
      }
    };
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        setIsOpen(false);
      }
    };
    document.addEventListener('mousedown', handleClickOutside);
    window.addEventListener('keydown', handleKeyDown);
    return () => {
      document.removeEventListener('mousedown', handleClickOutside);
      window.removeEventListener('keydown', handleKeyDown);
    };
  }, [isOpen]);

  // Average score per local day for subtle calendar cell tinting.
  const scoresMap = useMemo(() => {
    const totals = new Map<string, { sum: number; count: number }>();
    for (const entry of entries) {
      const key = isoToLocalDateKey(entry.occurred_at);
      if (!key) continue;
      const cur = totals.get(key) ?? { sum: 0, count: 0 };
      cur.sum += entry.score;
      cur.count += 1;
      totals.set(key, cur);
    }
    const result = new Map<string, number>();
    for (const [k, v] of totals) {
      result.set(k, Math.round(v.sum / v.count));
    }
    return result;
  }, [entries]);

  const year = viewDate.getFullYear();
  const month = viewDate.getMonth();

  const days = useMemo(() => {
    const daysInMonth = new Date(year, month + 1, 0).getDate();
    const firstDay = new Date(year, month, 1).getDay();
    const list: Array<Date | null> = [];
    for (let i = 0; i < firstDay; i++) {
      list.push(null);
    }
    for (let i = 1; i <= daysInMonth; i++) {
      list.push(new Date(year, month, i));
    }
    return list;
  }, [year, month]);

  const formattedValue = value ? value.substring(5).replace('-', '/') : '日期';
  const todayStr = formatLocalDateKey(new Date());

  return (
    <div className={`relative ${className}`} ref={containerRef}>
      <button
        type="button"
        onClick={() => setIsOpen((prev) => !prev)}
        className={`flex items-center gap-2 px-3.5 py-1.5 rounded-full border transition-all duration-300 shadow-sm group hover:shadow-md cursor-pointer ${
          value
            ? 'bg-gradient-to-r from-blue-50 to-rose-50 border-indigo-100 text-slate-700'
            : 'bg-white/90 border-white/60 text-slate-500 hover:bg-white hover:border-white backdrop-blur-md'
        }`}
      >
        <Calendar
          size={14}
          className={
            value ? 'text-indigo-500' : 'text-slate-400 group-hover:text-indigo-400 transition-colors'
          }
        />
        <span className="text-xs font-semibold tracking-wide min-w-[2.5rem] text-center">
          {formattedValue}
        </span>
        {value && (
          <span
            role="button"
            tabIndex={0}
            aria-label="清除日期筛选"
            onClick={(e) => {
              e.stopPropagation();
              onChange('');
              setIsOpen(false);
            }}
            onKeyDown={(e) => {
              if (e.key === 'Enter' || e.key === ' ') {
                e.preventDefault();
                e.stopPropagation();
                onChange('');
                setIsOpen(false);
              }
            }}
            className="ml-0.5 p-0.5 rounded-full bg-slate-200/60 hover:bg-rose-200/60 text-slate-500 hover:text-rose-600 transition-colors cursor-pointer"
          >
            <X size={10} strokeWidth={3} />
          </span>
        )}
      </button>

      {isOpen && (
        <div className="absolute top-full right-0 mt-3 z-50 w-72 bg-white/95 backdrop-blur-3xl rounded-[2rem] shadow-[0_20px_60px_-10px_rgba(0,0,0,0.15)] border border-white/80 overflow-hidden ring-1 ring-white/60">
          <div className="absolute top-[-20%] left-[-20%] w-[50%] h-[50%] bg-blue-200/30 blur-3xl rounded-full pointer-events-none" />
          <div className="absolute bottom-[-20%] right-[-20%] w-[50%] h-[50%] bg-rose-200/30 blur-3xl rounded-full pointer-events-none" />

          <div className="relative flex items-center justify-between px-6 py-4 border-b border-slate-100/50">
            <span className="text-base font-bold text-slate-800 tracking-tight font-editorial">
              {year}年{String(month + 1).padStart(2, '0')}月
            </span>
            <div className="flex gap-1">
              <button
                type="button"
                aria-label="上一个月"
                onClick={() => setViewDate(new Date(year, month - 1, 1))}
                className="p-1.5 hover:bg-white/60 rounded-full transition-colors text-slate-400 hover:text-slate-700 cursor-pointer"
              >
                <ChevronUp size={17} />
              </button>
              <button
                type="button"
                aria-label="下一个月"
                onClick={() => setViewDate(new Date(year, month + 1, 1))}
                className="p-1.5 hover:bg-white/60 rounded-full transition-colors text-slate-400 hover:text-slate-700 cursor-pointer"
              >
                <ChevronDown size={17} />
              </button>
            </div>
          </div>

          <div className="relative p-5">
            <div className="grid grid-cols-7 mb-2.5">
              {WEEKS.map((w) => (
                <div
                  key={w}
                  className="text-center text-[10px] text-slate-400 font-bold tracking-wider"
                >
                  {w}
                </div>
              ))}
            </div>

            <div className="grid grid-cols-7 gap-y-2.5 gap-x-1">
              {days.map((d, idx) => {
                if (!d) return <div key={`empty-${idx}`} />;
                const dStr = formatLocalDateKey(d);
                const isSelected = value === dStr;
                const isToday = todayStr === dStr;
                const score = scoresMap.get(dStr);
                const moodStyle = score !== undefined ? getMoodStyleByScore(score) : null;

                return (
                  <div key={dStr} className="flex justify-center">
                    <button
                      type="button"
                      onClick={() => {
                        onChange(dStr);
                        setIsOpen(false);
                      }}
                      style={{
                        background: isSelected
                          ? 'linear-gradient(to top right, #60a5fa, #818cf8)'
                          : moodStyle
                            ? moodStyle.bg
                            : undefined,
                        boxShadow: isSelected
                          ? '0 4px 6px -1px rgba(147, 197, 253, 0.5)'
                          : undefined,
                      }}
                      className={`w-8 h-8 rounded-full text-xs transition-all flex items-center justify-center relative font-medium cursor-pointer ${
                        isSelected
                          ? 'text-white'
                          : 'text-slate-600 hover:bg-white/80 hover:shadow-md'
                      } ${!isSelected && isToday ? 'text-rose-500 font-bold' : ''}`}
                    >
                      {d.getDate()}
                      {!isSelected && isToday && (
                        <span className="absolute -bottom-1 w-1 h-1 bg-rose-400 rounded-full" />
                      )}
                      {isSelected && moodStyle && (
                        <span
                          className="absolute bottom-1 w-1 h-1 rounded-full border border-white/60"
                          style={{ backgroundColor: moodStyle.color }}
                        />
                      )}
                    </button>
                  </div>
                );
              })}
            </div>
          </div>

          <div className="relative flex items-center justify-between px-6 py-3.5 border-t border-slate-100/50 bg-white/50">
            <button
              type="button"
              onClick={() => {
                onChange('');
                setIsOpen(false);
              }}
              className="text-xs text-slate-400 hover:text-slate-600 transition-colors font-medium hover:underline cursor-pointer"
            >
              清除
            </button>
            <button
              type="button"
              onClick={() => {
                onChange(todayStr);
                setViewDate(new Date());
                setIsOpen(false);
              }}
              className="text-xs text-indigo-600 hover:text-indigo-700 transition-colors font-bold bg-indigo-50 hover:bg-indigo-100 px-4 py-1.5 rounded-full shadow-sm cursor-pointer"
            >
              今天
            </button>
          </div>
        </div>
      )}
    </div>
  );
};
