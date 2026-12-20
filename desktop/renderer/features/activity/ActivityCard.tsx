import { Suspense, useMemo, useState, type CSSProperties } from 'react';
import { ChartPie, RotateCcw, Monitor } from 'lucide-react';
import { asLog, overviewData, Sunburst, useCategories, useDay, formatDuration } from './index';
import type { CardProps } from '@renderer/shared/widgets';
import { Loading } from '@renderer/shared/ui/Summary';

function Duration({ seconds }: { seconds: number }) {
  const hours = Math.floor(seconds / 3600),
    minutes = Math.floor(seconds / 60) % 60;
  if (seconds < 60)
    return (
      <>
        <em>{Math.floor(seconds)}</em> 秒
      </>
    );
  return (
    <>
      {hours > 0 && (
        <>
          <em>{hours}</em> 小时{' '}
        </>
      )}
      <em>{minutes}</em> 分钟
    </>
  );
}

export function ActivityCard({ today, frame }: CardProps) {
  const logs = useDay(today);
  const { categories, query } = useCategories();
  const [focus, setFocus] = useState<string | null>(null);
  const { groups, active } = useMemo(
    () => overviewData(today, 0, 24, (logs.data ?? []).map(asLog), categories, false),
    [today, logs.data, categories],
  );
  const selected = groups.flatMap((g) => [g, ...(g.children ?? [])]).find((g) => g.id === focus);
  const total = selected?.seconds ?? active;
  const legend = selected?.children ?? groups;
  const time =
    total < 60
      ? Math.floor(total) + '秒'
      : Math.floor(total / 3600) + ':' + String(Math.floor(total / 60) % 60).padStart(2, '0');
  return frame({
    target: { targetId: 'activity.home', params: { initialPage: 'overview' } },
    header: (action) => (
      <header>
        <h2>
          <Monitor className="lp-i" />
          <span className="act-head">
            电脑活动
            {active > 0 && (
              <>
                <i />
                <span>
                  <Duration seconds={active} />
                </span>
              </>
            )}
          </span>
        </h2>
        {action}
      </header>
    ),
    children: (
      <>
        {!logs.data || !query.data ? (
          <Loading
            failed={logs.isError || query.isError}
            retry={() => {
              void logs.refetch();
              void query.refetch();
            }}
          />
        ) : !active ? (
          <div className="lp-placeholder">
            <ChartPie className="lp-i" />
            今天还没有电脑活动
          </div>
        ) : (
          <div className="act">
            <div className="wheel">
              <div className="chart">
                <Suspense fallback={null}>
                  <Sunburst groups={legend} focus={null} onClick={setFocus} compact />
                </Suspense>
              </div>
              {selected ? (
                <button className="core" aria-label="返回全部分类" onClick={() => setFocus(null)}>
                  <RotateCcw />
                </button>
              ) : (
                <span className="core" title={formatDuration(total)}>
                  {time}
                </span>
              )}
            </div>
            <div className="act-side">
              {selected && (
                <div className="act-nav">
                  <button className="lp-ghost" onClick={() => setFocus(null)}>
                    <RotateCcw className="lp-i" />
                    全部
                  </button>
                  <span>
                    {selected.name}
                    <small>{formatDuration(total)}</small>
                  </span>
                </div>
              )}
              <div className="act-list" style={{ '--n': Math.min(legend.length, 4) } as CSSProperties}>
                {legend.map((g) => (
                  <button
                    key={g.id}
                    title={g.name + ' · ' + formatDuration(g.seconds)}
                    aria-disabled={!g.children?.length}
                    onClick={() => {
                      if (g.children?.length) setFocus(g.id);
                    }}
                  >
                    <b>
                      <i style={{ background: g.color }} />
                      <span>{g.name}</span>
                    </b>
                    <small>
                      <Duration seconds={g.seconds} />
                    </small>
                    <span className="ratio">{((100 * g.seconds) / total).toFixed(1)}%</span>
                  </button>
                ))}
              </div>
            </div>
          </div>
        )}
      </>
    ),
  });
}
