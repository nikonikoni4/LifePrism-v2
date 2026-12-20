import type { ReactNode } from 'react';
import type { CanvasTime } from '../widgets';

export function ReportDays({
  days,
  view,
  today,
  openDay,
  render,
}: CanvasTime & { render: (day: string) => { label: string; content: ReactNode } }) {
  return (
    <div className={'rp-days' + (view === 'monthly' ? ' many' : '')}>
      {days.map((date) => {
        const future = date > today;
        const { label, content } = render(date);
        return (
          <button
            key={date}
            title={date + ' ' + label}
            aria-label={date + ' ' + label}
            disabled={future}
            onClick={() => openDay(date)}
          >
            <span>
              {Number(date.slice(-2))}
              {view === 'weekly' ? '日' : ''}
            </span>
            {future ? <i className="rp-future" /> : content}
          </button>
        );
      })}
    </div>
  );
}
