import { WidgetCanvas } from '@renderer/features/canvas';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { useToday } from '@renderer/shared/time';
import { Landscape } from '@renderer/shared/ui/Landscape';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';

export default function HomePage({ nav }: PageComponentProps<'home.canvas'>) {
  const instance = useBackendStatusStore((s) => s.status.instanceId);
  const today = useToday();
  const phase = useDayPhase();
  const [year, month, day] = today.split('-').map(Number);
  const weekday = new Date(today + 'T00:00:00').toLocaleDateString('zh-CN', { weekday: 'long' });
  return (
    <main className="lp-home" aria-label="首页" data-phase={phase}>
      <Landscape phase={phase} />
      {instance && (
        <WidgetCanvas
          instance={instance}
          nav={nav}
          key={instance}
          time={{
            view: 'home',
            date: today,
            today,
            days: [today],
            openDay: (date) => nav.pushTarget({ targetId: 'report.view', params: { period: 'daily', date } }),
          }}
          header={() => (
            <div className="dateblock">
              <h1>
                {month}
                <span>月</span>
                {day}
                <span>日</span>
              </h1>
              <div className="weekday">
                <b>{weekday}</b>
                <small>{year} 年</small>
              </div>
            </div>
          )}
        />
      )}
    </main>
  );
}
