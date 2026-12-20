import type { MoodEntryDto } from '@bridge/types';
import type { CardProps } from '@renderer/shared/widgets';
import { ReportDays } from '@renderer/shared/ui/ReportDays';
import { Loading, clock } from '@renderer/shared/ui/Summary';
import { Sunset } from '@renderer/shared/ui/Illustrations';
import { localDay, shiftDay } from '@renderer/shared/calendar';
import { isoToLocalDateKey } from '@renderer/shared/time';
import { useMoodEntries } from './api';
import { getMoodStyleByScore, getMoodLabelByScore } from './moodColor';

function Face({ score }: { score: number }) {
  const { color } = getMoodStyleByScore(score);
  return (
    <svg className="rp-face" viewBox="0 0 32 32" aria-hidden="true">
      <circle cx={16} cy={16} r={15.5} fill={color} fillOpacity={0.58} />
      <path
        d={'M10.6 12v1.5m10.8-1.5v1.5 M11 19Q16 ' + (19 + (score - 50) * 0.17) + ' 21 19'}
        stroke="#392f2a"
        strokeWidth="1.9"
        fill="none"
        strokeLinecap="round"
      />
    </svg>
  );
}
const label = (e: MoodEntryDto) => e.mood_words.join(' · ') || getMoodLabelByScore(e.score);
export function MoodReport(props: CardProps) {
  const { frame, days, today, view, date, nav } = props;
  const first = days[0]!,
    last = days.at(-1)! > today ? today : days.at(-1)!;
  const query = useMoodEntries({
    startTime: localDay(first).toISOString(),
    endTime: localDay(shiftDay(last, 1)).toISOString(),
  });
  if (!query.data) return frame({ children: <Loading failed={query.isError} retry={query.refetch} /> });
  const byDay = new Map<string, MoodEntryDto>();
  const entries = query.data
    .filter((e) => {
      const d = isoToLocalDateKey(e.occurred_at);
      return d >= first && d <= last;
    })
    .sort((a, b) => Date.parse(a.occurred_at) - Date.parse(b.occurred_at));
  for (const entry of entries) byDay.set(isoToLocalDateKey(entry.occurred_at), entry);
  const day = view === 'daily';
  return frame({
    extra: <span className="rp-meta">{day ? entries.length + ' 次' : '记录了 ' + byDay.size + ' 天'}</span>,
    target: day ? { targetId: 'mindspace.mood', params: { day: date } } : undefined,
    children: (
      <div className="rp-journal">
        {day ? (
          entries.length ? (
            entries.map((e) => (
              <button
                className="rp-moment"
                key={e.id}
                onClick={() =>
                  nav.pushTarget({ targetId: 'mindspace.mood', params: { day: date, entryId: e.id } })
                }
              >
                <Face score={e.score} />
                <span className="rp-snippet">
                  <strong>
                    {label(e)} · {e.score} 分
                  </strong>
                  <span>
                    {clock(e.occurred_at)} {e.content || e.factors.join(' · ')}
                  </span>
                </span>
              </button>
            ))
          ) : (
            '这一天没有记录心情'
          )
        ) : (
          <ReportDays
            {...props}
            render={(d) => {
              const e = byDay.get(d);
              return e
                ? { label: '最近一次 ' + label(e) + ' ' + e.score + ' 分', content: <Face score={e.score} /> }
                : { label: '未记录心情', content: <i className="rp-missing" /> };
            }}
          />
        )}
        {view !== 'monthly' && <Sunset />}
      </div>
    ),
  });
}
