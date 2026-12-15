import React, { useMemo } from 'react';
import { Plus, Smile } from 'lucide-react';
import { useMoodEntries } from './api';
import { getMoodStyleByScore } from './moodColor';
import { isoToLocalDateKey } from './moodStats';

export interface DiaryMoodBarProps {
  dateKey: string;
  onOpenMood: () => void;
}

/**
 * Lightweight single-row strip rendered inside DiaryWorkspace to show that day's mood entries
 * and offer a direct shortcut to record mood (per docs/product/modules/心情.md §3.4).
 */
export const DiaryMoodBar: React.FC<DiaryMoodBarProps> = ({ dateKey, onOpenMood }) => {
  const { data: allEntries = [] } = useMoodEntries();

  const dayEntries = useMemo(
    () => allEntries.filter((entry) => isoToLocalDateKey(entry.occurred_at) === dateKey),
    [allEntries, dateKey],
  );

  return (
    <div
      data-testid="diary-mood-bar"
      className="mb-5 flex flex-wrap items-center gap-2 text-xs text-[#665d53]"
    >
      <span className="inline-flex items-center gap-1 text-[11px] text-[#8a8072]">
        <Smile className="w-3.5 h-3.5 text-[#9a7742]" />
        <span>当日心情</span>
      </span>

      {dayEntries.map((entry) => {
        const style = getMoodStyleByScore(entry.score);
        const timeStr = new Date(entry.occurred_at).toLocaleTimeString('zh-CN', {
          hour: '2-digit',
          minute: '2-digit',
          hour12: false,
        });
        const label =
          entry.mood_words.length > 0 ? entry.mood_words.slice(0, 2).join(' · ') : style.label;
        return (
          <button
            key={entry.id}
            type="button"
            onClick={onOpenMood}
            className="inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full bg-[#efeae0] hover:bg-[#e7dfd0] transition-colors cursor-pointer"
          >
            <span
              className="w-2 h-2 rounded-full shrink-0"
              style={{ backgroundColor: style.color }}
            />
            <span className="font-medium text-[#3b3328] tabular-score">{entry.score}</span>
            <span className="text-[#5d5448]">{label}</span>
            <span className="text-[10px] text-[#8a8072] tabular-nums">{timeStr}</span>
          </button>
        );
      })}

      <button
        type="button"
        onClick={onOpenMood}
        className="inline-flex items-center gap-1 px-2.5 py-1 rounded-full border border-dashed border-[#d7cbb5] text-[11px] text-[#7c6d58] hover:text-[#3b3328] hover:border-[#b9a684] transition-colors cursor-pointer"
      >
        <Plus className="w-3 h-3" />
        <span>{dayEntries.length > 0 ? '再记一笔' : '记录此刻心情'}</span>
      </button>
    </div>
  );
};
