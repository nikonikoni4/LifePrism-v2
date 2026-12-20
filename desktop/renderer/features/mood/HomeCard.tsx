import type { CardProps } from '@renderer/shared/widgets';
import { Summary, Loading, clock } from '@renderer/shared/ui/Summary';
import { Clock3 } from 'lucide-react';
import { Sunset } from '@renderer/shared/ui/Illustrations';
import { getMoodLabelByScore, useMoodEntries } from './index';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';
import type { MoodEntryDto } from '@bridge/types';
import { shiftDay } from '@renderer/shared/calendar';

export function MoodHome({ widget, today, frame }: CardProps) {
  return frame({
    target: { targetId: 'mindspace.mood', params: {} },
    children: <MoodCard today={today} wide={widget.size === 'm'} />,
  });
}
type DayProps = { today: string; wide: boolean };
const moodLabel = (e: MoodEntryDto) => e.mood_words.join(' · ') || getMoodLabelByScore(e.score);

export function MoodCard({ today, wide }: DayProps) {
  const { data, isError, refetch } = useMoodEntries({
    startTime: new Date(today + 'T00:00:00').toISOString(),
    endTime: new Date(shiftDay(today, 1) + 'T00:00:00').toISOString(),
  });
  if (!data) return <Loading failed={isError} retry={refetch} />;
  const entries = data
    .filter((e) => getTodayLocalDateKey(new Date(e.occurred_at)) === today)
    .sort((a, b) => Date.parse(a.occurred_at) - Date.parse(b.occurred_at));
  const entry = entries.at(-1);
  const recent = entries.slice(-3);
  return (
    <Summary
      title={entry ? moodLabel(entry) : '今天还没记心情'}
      excerpt={entry?.content.slice(0, 240) || entry?.factors.join(' · ')}
      art={<Sunset />}
      meta={
        entry && (
          <>
            <span>
              <b>{entry.score}</b> 分
            </span>
            <i />
            <span>
              <Clock3 className="lp-i" />
              {clock(entry.occurred_at)}
            </span>
          </>
        )
      }
    >
      {wide && (
        <>
          <div className="extra-label">
            今日心情变化<span>共 {entries.length} 次</span>
          </div>
          {entry ? (
            <div
              className="moments"
              style={{ gridTemplateColumns: 'repeat(' + recent.length + ',minmax(0,1fr))' }}
            >
              {recent.map((e) => (
                <div className="moment" key={e.id}>
                  <time>{clock(e.occurred_at)}</time>
                  <i />
                  <b title={moodLabel(e)}>{moodLabel(e)}</b>
                  <span>{e.score} 分</span>
                </div>
              ))}
            </div>
          ) : (
            <div className="lp-sub">记录后可查看最近三次心情</div>
          )}
        </>
      )}
    </Summary>
  );
}
