import { useState } from 'react';
import { BookOpen, Monitor, Smile } from 'lucide-react';
import { asLog, formatDuration, overviewData, useDay } from '@renderer/features/activity';
import { deriveDiaryDisplayTitle, shiftDateKey, useDiarySnapshot } from '@renderer/features/diary';
import { getMoodLabelByScore, useMoodEntries } from '@renderer/features/mood';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';

export interface RecordPreview {
  day: string;
  label: string;
  summary: string;
}

// Mounted only during explicit selection. Retain a dated display summary, never the source rows.
export function RecordPicker({ onPick }: { onPick: (record: RecordPreview) => void }) {
  const [day] = useState(() => getTodayLocalDateKey());
  const diary = useDiarySnapshot(day);
  const mood = useMoodEntries({
    startTime: new Date(day + 'T00:00:00').toISOString(),
    endTime: new Date(shiftDateKey(day, 1) + 'T00:00:00').toISOString(),
  });
  const logs = useDay(day);
  const latest = mood.data
    ?.filter((m) => getTodayLocalDateKey(new Date(m.occurred_at)) === day)
    .sort((a, b) => Date.parse(b.occurred_at) - Date.parse(a.occurred_at))[0];
  const seconds = logs.data && overviewData(day, 0, 24, logs.data.map(asLog), [], false).active;
  const options = [
    {
      Icon: BookOpen, label: '日记', query: diary,
      summary: diary.data?.state === 'active' && deriveDiaryDisplayTitle(diary.data.entry.content_md),
    },
    {
      Icon: Monitor, label: '电脑活动', query: logs,
      summary: seconds && formatDuration(seconds),
    },
    {
      Icon: Smile, label: '心情', query: mood,
      summary: latest && (latest.mood_words.join(' · ') || getMoodLabelByScore(latest.score)),
    },
  ];
  return (
    <div role="group" aria-label="引用今日记录" className="chat-options">
      {options.map(({ Icon, label, query, summary }) => (
        <button
          type="button"
          key={label}
          disabled={!summary || query.isError}
          onClick={() => summary && onPick({ day, label, summary })}
        >
          <Icon size={16} />今日{label}
          <span>{query.isError ? '读取失败' : query.isPending ? '读取中…' : summary || '暂无记录'}</span>
        </button>
      ))}
    </div>
  );
}
