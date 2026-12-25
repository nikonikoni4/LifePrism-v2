import { useEffect, useMemo, useState, type CSSProperties } from 'react';
import { Clock } from 'lucide-react';
import type { CardProps } from '@renderer/shared/widgets';
import { Loading } from '@renderer/shared/ui/Summary';
import { adjustBrightness } from './Blocks';
import { useCategories, useDay, useDayTimeBlocks } from './data';
import {
  buildHomeTimelineSnapshot,
  DEFAULT_HOME_TIMELINE_HOURS,
  shouldShowHourTick,
} from './recentTimelineModel';
import { hexToRgba, resolveTimeBlockSwatch } from './timeBlockModel';
import { asLog } from './timelineModel';

const HOUR_HEIGHT = 44;

function useNowMinute(): Date {
  const [now, setNow] = useState(() => new Date());
  useEffect(() => {
    const sync = () => setNow(new Date());
    const id = window.setInterval(sync, 60_000);
    window.addEventListener('focus', sync);
    document.addEventListener('visibilitychange', sync);
    return () => {
      window.clearInterval(id);
      window.removeEventListener('focus', sync);
      document.removeEventListener('visibilitychange', sync);
    };
  }, []);
  return now;
}

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

export function TimelineHomeCard({ today, frame, nav, editing }: CardProps) {
  const now = useNowMinute();
  const logsQuery = useDay(today);
  const blocksQuery = useDayTimeBlocks(today);
  const { categories, query: categoriesQuery } = useCategories();

  const logs = useMemo(() => (logsQuery.data ?? []).map(asLog), [logsQuery.data]);
  const timeBlocks = useMemo(() => blocksQuery.data ?? [], [blocksQuery.data]);

  const snap = useMemo(
    () =>
      buildHomeTimelineSnapshot({
        timeBlocks,
        logs,
        categories,
        day: today,
        now,
        windowHours: DEFAULT_HOME_TIMELINE_HOURS,
      }),
    [timeBlocks, logs, categories, today, now],
  );

  const target = {
    targetId: 'activity.home' as const,
    params: { initialPage: 'timeline' as const, day: today },
  };
  const openTimeline = () => {
    if (!editing) nav.pushTarget(target);
  };

  const pending =
    (logsQuery.isPending && blocksQuery.isPending) ||
    (!logsQuery.data && !blocksQuery.data && !logsQuery.isError && !blocksQuery.isError);
  const allFailed = logsQuery.isError && blocksQuery.isError && !logsQuery.data && !blocksQuery.data;
  const totalHeight = snap.window.hourCount * HOUR_HEIGHT;
  const nowY = Math.max(
    0,
    Math.min(totalHeight, (snap.window.nowHourFloat - snap.window.startHour) * HOUR_HEIGHT),
  );
  const showBoth = snap.hasVisibleTimeBlocks && snap.hasVisiblePcActivity;
  const tbWidthPct = showBoth ? 40 : snap.hasVisibleTimeBlocks ? 100 : 0;
  const pcLeftPct = showBoth ? 40 : 0;
  const pcWidthPct = showBoth ? 60 : snap.hasVisiblePcActivity ? 100 : 0;

  return frame({
    name: '时间线',
    target,
    header: (action) => (
      <header>
        <h2>
          <Clock className="lp-i" />
          <span className="act-head">
            时间线
            <i />
            <span className="tl-home-sub">{snap.window.subtitle}</span>
          </span>
        </h2>
        {action}
      </header>
    ),
    children: pending || allFailed ? (
      <Loading
        failed={allFailed}
        retry={() => {
          void logsQuery.refetch();
          void blocksQuery.refetch();
          void categoriesQuery.refetch();
        }}
      />
    ) : (
      <div
        className="tl-home-hit"
        role={editing ? undefined : 'button'}
        tabIndex={editing ? undefined : 0}
        aria-label={editing ? undefined : '查看完整时间线'}
        onClick={openTimeline}
        onKeyDown={(e) => {
          if (!editing && (e.key === 'Enter' || e.key === ' ')) {
            e.preventDefault();
            openTimeline();
          }
        }}
      >
        {snap.isEmpty ? (
          <div className="tl-home-empty">
            <div className="tl-home-empty-ico" aria-hidden="true">
              <Clock className="lp-i" />
            </div>
            <div>
              <strong>近 {DEFAULT_HOME_TIMELINE_HOURS} 小时暂无记录</strong>
              <span>点击查看全天时间线</span>
            </div>
          </div>
        ) : (
          <div className="tl-home-frame">
            <div className="tl-home-canvas" style={{ height: `${totalHeight}px` }}>
              <div className="tl-home-ruler-bg" />

              {showBoth &&
                snap.timeBlocks.map((block) => {
                  const swatch = resolveTimeBlockSwatch(block.color);
                  const top = (block.visibleStartHour - snap.window.startHour) * HOUR_HEIGHT;
                  const height = Math.max(10, (block.visibleEndHour - block.visibleStartHour) * HOUR_HEIGHT);
                  return (
                    <div
                      key={`wash-${block.id}`}
                      className="tl-home-wash"
                      style={
                        {
                          top: `${top}px`,
                          height: `${height}px`,
                          '--tb-wash-light': hexToRgba(swatch.fill, 0.24),
                          '--tb-wash-dark': hexToRgba(swatch.accent, 0.14),
                        } as CSSProperties
                      }
                    />
                  );
                })}

              {Array.from({ length: snap.window.hourCount + 1 }, (_, idx) => {
                const hr = snap.window.startHour + idx;
                const y = idx * HOUR_HEIGHT;
                const tickTop = idx === 0 ? 4 : idx === snap.window.hourCount ? totalHeight - 11 : y - 5;
                const showTick = shouldShowHourTick(hr, snap.window, HOUR_HEIGHT);
                return (
                  <div key={`hr-${hr}`}>
                    {idx > 0 && idx < snap.window.hourCount && (
                      <div className="tl-home-gridline" style={{ top: `${y}px` }} />
                    )}
                    {showTick && (
                      <div className="tl-home-tick" style={{ top: `${tickTop}px` }}>
                        {pad2(hr)}:00
                      </div>
                    )}
                  </div>
                );
              })}

              {totalHeight - nowY > 2 && (
                <div
                  className="tl-home-future"
                  style={{ top: `${nowY}px`, height: `${totalHeight - nowY}px` }}
                />
              )}

              {snap.hasVisibleTimeBlocks && (
                <div className="tl-home-track">
                  <div className="tl-home-col" style={{ width: `${tbWidthPct}%` }}>
                    {snap.timeBlocks.map((block) => {
                      const swatch = resolveTimeBlockSwatch(block.color);
                      const top = (block.visibleStartHour - snap.window.startHour) * HOUR_HEIGHT + 1.5;
                      const height = Math.max(
                        18,
                        (block.visibleEndHour - block.visibleStartHour) * HOUR_HEIGHT - 3,
                      );
                      const laneW = 100 / Math.max(1, block.laneCount);
                      const leftPct = block.lane * laneW;
                      return (
                        <div
                          key={`tb-${block.id}`}
                          className={
                            'tl-home-tb' +
                            (block.clippedTop ? ' clipped-top' : '') +
                            (block.clippedBottom ? ' clipped-bottom' : '')
                          }
                          style={
                            {
                              top: `${top}px`,
                              height: `${height}px`,
                              left: `calc(${leftPct}% + 3px)`,
                              width: `calc(${laneW}% - 5px)`,
                              '--tb-fill-light': hexToRgba(swatch.fill, 0.72),
                              '--tb-fill-dark': hexToRgba(swatch.accent, 0.24),
                              '--tb-ink-light': swatch.ink,
                              '--tb-ink-dark': swatch.fill,
                            } as CSSProperties
                          }
                        >
                          <span className="tl-home-tb-bar" style={{ background: swatch.accent }} />
                          <span className="tl-home-tb-name">{block.content}</span>
                        </div>
                      );
                    })}
                  </div>
                </div>
              )}

              {snap.hasVisiblePcActivity && (
                <div className="tl-home-track">
                  <div
                    className="tl-home-col"
                    style={{ left: `${pcLeftPct}%`, width: `${pcWidthPct}%` }}
                  >
                    {snap.pcHours.map((row) => {
                      const idx = row.hour - snap.window.startHour;
                      const nameThreshold = showBoth ? 24 : 14;
                      return (
                        <div
                          key={`pc-${row.hour}`}
                          className="tl-home-pc-row"
                          style={{ top: `${idx * HOUR_HEIGHT}px`, height: `${HOUR_HEIGHT}px` }}
                        >
                          {row.categories.map((cat) => {
                            const lightTop = hexToRgba(cat.softColor, 0.92);
                            const lightBot = hexToRgba(adjustBrightness(cat.softColor, -18), 0.96);
                            const darkTop = hexToRgba(adjustBrightness(cat.softColor, -42), 0.86);
                            const darkBot = hexToRgba(adjustBrightness(cat.softColor, -66), 0.92);
                            return (
                              <div
                                key={`${row.hour}-${cat.id}`}
                                className="tl-home-pc-seg"
                                style={
                                  {
                                    width: `${cat.pct.toFixed(2)}%`,
                                    '--pc-grad-light': `linear-gradient(135deg, ${lightTop}, ${lightBot})`,
                                    '--pc-grad-dark': `linear-gradient(135deg, ${darkTop}, ${darkBot})`,
                                  } as CSSProperties
                                }
                              >
                                {cat.pct >= nameThreshold && (
                                  <span className="tl-home-pc-label">{cat.name}</span>
                                )}
                              </div>
                            );
                          })}
                          {row.emptyPct > 1 && <div className="tl-home-pc-idle" />}
                        </div>
                      );
                    })}
                  </div>
                </div>
              )}

              <div className="tl-home-now" style={{ top: `${nowY}px` }} />
              <div
                className="tl-home-now-tag"
                style={{ top: `${Math.max(2, Math.min(totalHeight - 11, nowY - 4.5))}px` }}
              >
                {snap.window.nowLabel}
              </div>
            </div>
          </div>
        )}
      </div>
    ),
  });
}
