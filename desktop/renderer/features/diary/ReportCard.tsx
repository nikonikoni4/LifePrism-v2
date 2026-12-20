import { Check } from 'lucide-react';
import type { CardProps } from '@renderer/shared/widgets';
import { Plant } from '@renderer/shared/ui/Illustrations';
import { ReportDays } from '@renderer/shared/ui/ReportDays';
import { Loading, preview } from '@renderer/shared/ui/Summary';
import { useDiarySearch } from './api';

export function DiaryReport(props: CardProps) {
  const { frame, days, date, today, view } = props;
  const query = useDiarySearch({
    keyword: '',
    startDate: days[0],
    endDate: days.at(-1)! > today ? today : days.at(-1),
    enabled: true,
  });
  if (!query.data) return frame({ children: <Loading failed={query.isError} retry={query.refetch} /> });
  const entries = new Map(query.data.map((e) => [e.date, e]));
  const counts = days.filter((day) => day <= today).map((day) => entries.get(day)?.word_count ?? 0);
  const day = view === 'daily';
  const item = entries.get(date);
  const text = preview(item?.content_md ?? '');
  return frame({
    extra: (
      <span className="rp-meta">
        {!day && '写了 ' + counts.filter((n) => n > 0).length + ' 天 · '}
        {counts.reduce((s, v) => s + v, 0).toLocaleString()} 字
      </span>
    ),
    target: day
      ? { targetId: 'diary.day', params: { date, initialMode: item ? 'read' : 'edit' } }
      : undefined,
    children: (
      <div className="rp-journal">
        {day ? (
          <button
            className="rp-snippet"
            onClick={() =>
              props.nav.pushTarget({
                targetId: 'diary.day',
                params: { date, initialMode: item ? 'read' : 'edit' },
              })
            }
          >
            <strong>{text.title || (item ? '暂无正文' : '这一天没有写日记')}</strong>
            <span>{text.excerpt}</span>
          </button>
        ) : (
          <ReportDays
            {...props}
            render={(d) => {
              const n = entries.get(d)?.word_count ?? 0;
              return {
                label: n ? n + ' 字' : '未写日记',
                content: n ? (
                  <i style={{ opacity: Math.min(1, 0.52 + n / 1200) }}>
                    <Check size={15} />
                  </i>
                ) : (
                  <i className="rp-missing" />
                ),
              };
            }}
          />
        )}
        {view !== 'monthly' && <Plant />}
      </div>
    ),
  });
}
