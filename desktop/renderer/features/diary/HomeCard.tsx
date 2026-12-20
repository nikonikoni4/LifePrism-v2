import type { CardProps } from '@renderer/shared/widgets';
import { Summary, Loading, preview, clock } from '@renderer/shared/ui/Summary';
import { Check, Flame } from 'lucide-react';
import { calculateStreakStats, shiftDateKey, useAllDiaries } from './index';
import { Plant } from '@renderer/shared/ui/Illustrations';

export function DiaryHome({ widget, today, frame }: CardProps) {
  return frame({
    target: { targetId: 'diary.day', params: { date: today, initialMode: 'read' } },
    children: <DiaryCard today={today} wide={widget.size === 'm'} />,
  });
}
type DayProps = { today: string; wide: boolean };
export function DiaryCard({ today, wide }: DayProps) {
  const { data, isError, refetch } = useAllDiaries();
  if (!data) return <Loading failed={isError} retry={refetch} />;
  const byDate = Object.fromEntries(data.map((e) => [e.date, e]));
  const entry = byDate[today];
  const stats = calculateStreakStats(byDate, today);
  const days = Array.from({ length: 7 }, (_, i) => shiftDateKey(today, i - 6));
  const written = (key: string) => (byDate[key]?.word_count ?? 0) > 0;
  const text = preview(entry?.content_md ?? '');
  return (
    <Summary
      title={text.title || (entry ? '暂无正文' : '今天还没写日记')}
      excerpt={text.excerpt}
      art={<Plant />}
      meta={
        entry && (
          <>
            <span>
              已写 <b>{entry.word_count}</b> 字
            </span>
            <i />
            <span>
              <Flame className="lp-i" />
              连续 {stats.currentStreak} 天
            </span>
            {wide && (
              <>
                <i className="edit-time" />
                <span className="edit-time">{clock(entry.updated_at)} 编辑</span>
              </>
            )}
          </>
        )
      }
    >
      {wide && (
        <>
          <div className="extra-label">
            近 7 天<span>写了 {days.filter(written).length} 天</span>
          </div>
          <div className="days">
            {days.map((key) => (
              <div
                key={key}
                title={key + (written(key) ? ' 已写' : ' 未写')}
                className={'day' + (written(key) ? ' written' : '') + (key === today ? ' today' : '')}
              >
                {Number(key.slice(-2))}
                <i>{written(key) && <Check className="lp-i" />}</i>
              </div>
            ))}
          </div>
        </>
      )}
    </Summary>
  );
}
