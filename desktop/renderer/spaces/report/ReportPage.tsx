import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ArrowLeft, ChevronLeft, ChevronRight, ChevronDown, X } from 'lucide-react';
import { WidgetCanvas } from '@renderer/features/canvas';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { createVisitState, type PageComponentProps } from '@renderer/shared/navigation';
import { periodDays, rangeLabel, shiftPeriod, weekday } from '@renderer/shared/calendar';
import { useFollowTodayDate, isValidLocalDateKey } from '@renderer/shared/time';
import type { Period } from '@renderer/shared/widgets';
import { Landscape } from '@renderer/shared/ui/Landscape';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';
import './report.css';

const scrollPositions = createVisitState<number>();
const periods = ['daily', 'weekly', 'monthly'] as const;
const names = { daily: '日', weekly: '周', monthly: '月' };
const present = { daily: '今天', weekly: '本周', monthly: '本月' };
function Calendar({
  date,
  today,
  days,
  close,
  choose,
}: {
  date: string;
  today: string;
  days: readonly string[];
  close: () => void;
  choose: (p: Period, d: string) => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [month, setMonth] = useState(date);
  const all = periodDays('monthly', month);
  useEffect(() => {
    const el = dialog.current!;
    el.showModal();
    return () => el.close();
  }, []);
  return (
    <dialog
      ref={dialog}
      className="rp-calendar"
      aria-label="选择日期"
      onCancel={close}
      onClick={(e) => {
        if (e.target === e.currentTarget) close();
      }}
    >
      <div>
        <header>
          <h2>选择日期</h2>
          <button aria-label="关闭日历" onClick={close}>
            <X size={18} />
          </button>
        </header>
        <header>
          <button aria-label="上个月" onClick={() => setMonth(shiftPeriod('monthly', month, -1))}>
            <ChevronLeft size={18} />
          </button>
          <b>{rangeLabel('monthly', month)}</b>
          <button
            aria-label="下个月"
            disabled={all.includes(today)}
            onClick={() => setMonth(shiftPeriod('monthly', month, 1))}
          >
            <ChevronRight size={18} />
          </button>
        </header>
        <div className="rp-dates">
          {[...'一二三四五六日'].map((s) => (
            <span key={s}>{s}</span>
          ))}
          {all.map((d, i) => (
            <button
              key={d}
              aria-label={d}
              style={i === 0 ? { gridColumnStart: weekday(d) + 1 } : undefined}
              aria-pressed={days.includes(d)}
              aria-current={today === d ? 'date' : undefined}
              disabled={d > today}
              onClick={() => choose('daily', d)}
            >
              {Number(d.slice(-2))}
            </button>
          ))}
        </div>
        <footer>
          <small>点日期进入日回顾</small>
          <button
            className="lp-pill lp-primary"
            onClick={() => choose('monthly', month > today ? today : month)}
          >
            查看 {Number(month.slice(5, 7))} 月
          </button>
        </footer>
      </div>
    </dialog>
  );
}
export function ReportPage({ params, nav }: PageComponentProps<'report.view'>) {
  const instance = useBackendStatusStore((s) => s.status.instanceId);
  const phase = useDayPhase();
  const root = useRef<HTMLElement>(null);
  const [picked, , today] = useFollowTodayDate(params.date);
  const date = picked > today ? today : picked;
  const period = params.period ?? 'daily';
  const days = periodDays(period, date);
  const [calendar, setCalendar] = useState(false);
  const [stuck, setStuck] = useState(false);
  const { from } = params;
  const change = (p: Period, d: string) => {
    setCalendar(false);
    if (!isValidLocalDateKey(d) || d > today) return;
    // Leaving a drilled-down day must consume its temporary visit, including
    // when switching to a different period instead of pressing Back.
    if (from && nav.canGoBack && p !== 'daily') {
      nav.goBack();
      if (p === from.period && periodDays(p, from.date).includes(d)) return;
    }
    nav.replaceTarget({
      targetId: 'report.view',
      params: { period: p, date: d, ...(from && p === 'daily' ? { from } : {}) },
    });
  };
  function openDay(day: string) {
    setCalendar(false);
    if (day > today || !isValidLocalDateKey(day)) return;
    if (period === 'daily') {
      change('daily', day);
      return;
    }
    nav.pushTarget({
      targetId: 'report.view',
      params: { period: 'daily', date: day, from: { period, date } },
    });
  }
  // Reapply the visit offset after lazy cards and the persisted layout have measured.
  useLayoutEffect(() => {
    const el = root.current;
    if (!el || !instance) return;
    const top = scrollPositions.get(nav, instance) ?? 0;
    let observer: ResizeObserver | undefined;
    function restore() {
      if (!el || !top) return;
      el.scrollTop = top;
      if (el.scrollTop >= top - 1) observer?.disconnect();
    }
    if (top && typeof ResizeObserver !== 'undefined') {
      observer = new ResizeObserver(restore);
      const wrap = el.querySelector('.lp-wrap');
      if (wrap) observer.observe(wrap);
    }
    restore();
    const stop = () => observer?.disconnect();
    el.addEventListener('wheel', stop);
    return () => {
      stop();
      el.removeEventListener('wheel', stop);
      scrollPositions.set(nav, instance, el.scrollTop);
    };
  }, [instance, nav]);
  return (
    <main
      ref={root}
      aria-label="回顾"
      data-phase={phase}
      className={'lp-home rp-page' + (stuck ? ' rp-stuck' : '')}
      onScroll={(e) => setStuck(e.currentTarget.scrollTop > 24)}
    >
      <Landscape phase={phase} />
      {instance && (
        <WidgetCanvas
          key={instance + period}
          instance={instance}
          nav={nav}
          time={{ view: period, date, days, today, openDay }}
          header={(editing) => (
            <>
              <div className="rp-title">
                <h1>回顾</h1>
                <div className="rp-tabs" role="group" aria-label="回顾视角" inert={editing}>
                  {periods.map((p) => (
                    <button
                      key={p}
                      aria-pressed={p === period}
                      aria-label={names[p] + '回顾'}
                      onClick={() => {
                        if (p !== period) change(p, date);
                      }}
                    >
                      {names[p]}
                    </button>
                  ))}
                </div>
              </div>
              <nav aria-label="时间选择" inert={editing}>
                <button
                  aria-label={'上一' + names[period]}
                  onClick={() => change(period, shiftPeriod(period, date, -1))}
                >
                  <ChevronLeft size={19} />
                </button>
                <button
                  className="rp-date"
                  onClick={() => setCalendar(true)}
                  aria-label={'打开日历，' + rangeLabel(period, date)}
                >
                  {rangeLabel(period, date)}
                  <ChevronDown size={15} />
                </button>
                <button
                  aria-label={'下一' + names[period]}
                  disabled={days.includes(today)}
                  onClick={() => {
                    const next = shiftPeriod(period, date, 1);
                    change(period, next > today ? today : next);
                  }}
                >
                  <ChevronRight size={19} />
                </button>
                {!days.includes(today) && (
                  <button className="lp-pill" onClick={() => change(period, today)}>
                    {present[period]}
                  </button>
                )}
              </nav>
            </>
          )}
          above={
            from && nav.canGoBack ? (
              <div className="rp-back">
                <button className="lp-pill" onClick={nav.goBack}>
                  <ArrowLeft size={16} />
                  返回{names[from.period]}回顾
                </button>
                {rangeLabel(from.period, from.date)}
              </div>
            ) : null
          }
        />
      )}
      {calendar && (
        <Calendar
          date={date}
          today={today}
          days={days}
          close={() => setCalendar(false)}
          choose={(p, d) => (p === 'daily' ? openDay(d) : change(p, d))}
        />
      )}
    </main>
  );
}
export default ReportPage;
