import { useQuery } from '@tanstack/react-query';
import { Check, Clock3, Flame, Compass, Leaf } from 'lucide-react';
import { calculateStreakStats, shiftDateKey, useAllDiaries } from '@renderer/features/diary';
import { getMoodLabelByScore, useMoodEntries } from '@renderer/features/mood';
import { valuesApi } from '@renderer/features/values';
import { commitmentsApi } from '@renderer/features/commitments';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';
import type { MoodEntryDto } from '@bridge/types';
import { Plant, Sunset, Forest } from './Illustrations';
import { Summary, Loading, preview, clock } from './Summary';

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

const moodLabel = (e: MoodEntryDto) => e.mood_words.join(' · ') || getMoodLabelByScore(e.score);

export function MoodCard({ today, wide }: DayProps) {
  const { data, isError, refetch } = useMoodEntries({
    startTime: new Date(today + 'T00:00:00').toISOString(),
    endTime: new Date(shiftDateKey(today, 1) + 'T00:00:00').toISOString(),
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

export function PrincipleCard({
  source,
  wide,
  instance,
}: {
  source: 'values' | 'commitments';
  wide: boolean;
  instance: string;
}) {
  const values = useQuery({
    queryKey: ['values', instance, 'home'],
    queryFn: valuesApi.getUniverse,
    enabled: source === 'values',
  });
  const commitments = useQuery({
    queryKey: ['commitments', instance, 'home'],
    queryFn: () => commitmentsApi.list('active'),
    enabled: source === 'commitments',
  });
  if (source === 'values') {
    if (!values.data) return <Loading failed={values.isError} retry={values.refetch} />;
    const value = values.data.values[0];
    const scenario = value?.scenarios.find((item) => item.practice || item.commitment);
    return (
      <Summary
        title={value?.keyword || '还没有个人价值'}
        excerpt={value?.essence.slice(0, 240)}
        art={<Forest />}
        meta={
          value && (
            <span>
              <Compass className="lp-i" />
              {value.scenarios.length} 个生活场景
            </span>
          )
        }
      >
        {wide && (
          <div className="words">
            <div className="extra-label">如何践行</div>
            <p>{scenario?.practice || scenario?.commitment || '暂无践行场景'}</p>
          </div>
        )}
      </Summary>
    );
  }
  if (!commitments.data) return <Loading failed={commitments.isError} retry={commitments.refetch} />;
  const entry = commitments.data.items[0];
  const text = preview(entry?.content ?? '');
  return (
    <Summary
      title={text.title || '暂无生效承诺'}
      excerpt={text.excerpt || entry?.status_note}
      art={<Forest />}
      meta={
        entry && (
          <span>
            <Leaf className="lp-i" />共 {commitments.data.total} 条生效承诺
          </span>
        )
      }
    >
      {wide && (
        <div className="words">
          <div className="extra-label">我看重的价值</div>
          <p>{entry?.value_label || '暂无关联价值'}</p>
        </div>
      )}
    </Summary>
  );
}
