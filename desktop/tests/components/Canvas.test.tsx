import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, within, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { Check } from 'lucide-react';
import type { DesktopBridgeApi } from '@bridge/types';
import { homeCommand, type HomeCommand, type HomeLayout, type CanvasView } from '@bridge/home';
import {
  appCatalog,
  buildAndValidateCatalog,
  REGISTERED_MODULES,
  DEFAULT_DOCK_ENTRIES,
} from '@renderer/app/catalog';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { WidgetRegistry, extension, type WidgetDefinition } from '@renderer/shared/widgets';
import { formatLocalDateKey } from '@renderer/shared/time';
import HomePage from '@renderer/spaces/home/HomePage';
import ReportPage from '@renderer/spaces/report/ReportPage';
// Load lazy report chart dependencies before timing view assertions in jsdom.
import '@renderer/features/activity/report/TrendCard';
import '@renderer/features/activity/report/DistributionCard';

const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  delete window.lifeprism;
  vi.restoreAllMocks();
});
const click = (name: string | RegExp) => fireEvent.click(screen.getByRole('button', { name }));
const habit: WidgetDefinition = {
  ...extension('habits.checkin'),
  title: '习惯',
  detail: '按周期查看习惯',
  icon: Check,
  sizes: ['s', 'm'],
  views: { home: { size: 's' }, weekly: { size: 's' } },
  configureOnAdd: true,
  settings: ({ widget, apply }) => (
    <button onClick={() => apply({ ...widget, kind: 'habits.checkin', options: { habitId: 'walk' } })}>
      绑定散步
    </button>
  ),
  component: ({ frame, days, widget }) =>
    frame({
      children: (
        <p>
          习惯 {days.length} 天 {widget.size} {'options' in widget && widget.options?.habitId}
        </p>
      ),
    }),
};
const moduleUnderTest = { moduleId: 'fixture-habit-widget', targets: [], widgets: [habit] };
function setup(layouts: Partial<Record<CanvasView, HomeLayout>> = {}) {
  const home = vi.fn(async (input: HomeCommand) => {
    const command = homeCommand.parse(input);
    const view = command.view ?? 'home';
    if (command.action === 'save') layouts[view] = command.layout;
    return layouts[view] ?? null;
  });
  const activity = vi.fn(async ({ kind }: { kind: string }) =>
    kind === 'categories'
      ? [{ id: 'work', name: '工作', enabled: true, color: '#246ABC', parent_id: null }]
      : {
          total: 1,
          items: [
            {
              id: 'log',
              category_id: 'work',
              subcategory_id: null,
              app: 'Editor',
              title: '',
              started_at: new Date(2024, 0, 3, 10).toISOString(),
              ended_at: new Date(2024, 0, 3, 11).toISOString(),
            },
          ],
        },
  );
  window.lifeprism = {
    home,
    activity,
    diary: { list: vi.fn(async () => [{ date: '2024-01-03', word_count: 60, content_md: '出发' }]) },
    mood: { listEntries: async () => [] },
    records: { load: async () => ({ types: [], entries: [] }) },
  } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'test' } });
  const nav = {
    visitId: 'a',
    visitKey: {},
    canGoBack: false,
    backLabel: null,
    pushTarget: vi.fn(),
    replaceTarget: vi.fn(),
    goBack: vi.fn(),
    selectSpace: vi.fn(),
  };
  const open = (view: CanvasView, widgets = appCatalog.widgets) =>
    render(
      <QueryClientProvider client={createAppQueryClient()}>
        <WidgetRegistry.Provider value={widgets}>
          {view === 'home' ? (
            <HomePage params={{}} nav={nav} />
          ) : (
            <ReportPage params={{ period: view, date: '2024-01-03' }} nav={{ ...nav }} />
          )}
        </WidgetRegistry.Provider>
      </QueryClientProvider>,
    );
  return { home, nav, layouts, open, activity };
}
it.each(['home', 'weekly'] as const)(
  'accepts a new module on %s through registration alone and preserves its slot if removed',
  async (view) => {
    const registry = buildAndValidateCatalog(
      [...REGISTERED_MODULES, moduleUnderTest],
      DEFAULT_DOCK_ENTRIES,
    ).widgets;
    const { open, layouts } = setup({ [view]: { version: 1, widgets: [] } });
    const edit = view === 'home' ? '编辑首页' : '编辑回顾';
    const first = open(view, registry);
    await screen.findByText(/还没有小组件/);
    click(edit);
    click('添加组件');
    click('添加习惯');
    click('绑定散步');
    click('习惯切换至宽卡');
    click('完成');
    await screen.findByRole('button', { name: edit });
    expect(layouts[view]?.widgets).toMatchObject([
      { kind: 'habits.checkin', size: 'm', options: { habitId: 'walk' } },
    ]);
    first.unmount();
    const unavailable = open(view);
    await screen.findByText(/已保留原配置/);
    click(edit);
    click('完成');
    await screen.findByRole('button', { name: edit });
    unavailable.unmount();
    open(view, registry);
    expect(await screen.findByText(view === 'home' ? '习惯 1 天 m walk' : '习惯 7 天 m walk')).toBeVisible();
  },
);
it('rejects duplicate contributions at assembly and filters unavailable views', async () => {
  expect(() =>
    buildAndValidateCatalog(
      [...REGISTERED_MODULES, moduleUnderTest, { ...moduleUnderTest, moduleId: 'copy' }],
      DEFAULT_DOCK_ENTRIES,
    ),
  ).toThrow(/Duplicate widget/);
  const { open } = setup({ monthly: { version: 1, widgets: [] } });
  open(
    'monthly',
    buildAndValidateCatalog([...REGISTERED_MODULES, moduleUnderTest], DEFAULT_DOCK_ENTRIES).widgets,
  );
  await screen.findByText(/还没有小组件/);
  click('编辑回顾');
  click('添加组件');
  expect(screen.queryByRole('button', { name: '添加习惯' })).toBeNull();
});
it('shares a date range and one logs query, links a day and edits charts independently', async () => {
  const { open, nav, activity, layouts } = setup();
  open('weekly');
  const plot = await screen.findByRole('group', { name: '电脑活动折线图' });
  const ring = await screen.findByRole('img', { name: '活跃时长旭日图' });
  expect(window.lifeprism?.diary.list).toHaveBeenCalledWith(
    expect.objectContaining({ startDate: '2024-01-01', endDate: '2024-01-07' }),
  );
  const path = plot.querySelector('path');
  expect(path).toHaveAttribute('stroke', '#246ABC');
  // All 7 past days in this week must stay connected (defaulting missing days to 0, single M command)
  // and render solid dots without white cutout strokes.
  expect(path?.getAttribute('d')?.match(/M/g)).toHaveLength(1);
  const circles = Array.from(plot.querySelectorAll('circle'));
  expect(circles).toHaveLength(7);
  expect(circles.every((c) => !c.getAttribute('stroke'))).toBe(true);
  expect(ring).toHaveAttribute('data-colors', '#246ABC');
  expect(activity.mock.calls.filter(([arg]) => arg.kind === 'logs')).toHaveLength(1);
  click('展开工作');
  expect(screen.getByText('Editor')).toBeVisible();
  fireEvent.click(within(plot).getByRole('button', { name: /进入日回顾 1月3日/ }));
  expect(nav.pushTarget).toHaveBeenCalledWith({
    targetId: 'report.view',
    params: { period: 'daily', date: '2024-01-03', from: { period: 'weekly', date: '2024-01-03' } },
  });
  click('编辑回顾');
  click('移除电脑活动趋势');
  click('时间分配切换至宽卡');
  click('完成');
  await waitFor(() =>
    expect(layouts.weekly?.widgets.map((w) => w.kind)).toEqual([
      'activity.distribution',
      'diary.summary',
      'mood.summary',
    ]),
  );
  expect(layouts.weekly?.widgets[0]?.size).toBe('m');
  expect(layouts.daily).toBeUndefined();
});
it('navigates with an empty canvas and without any activity queries', async () => {
  const { open, nav, activity } = setup({ monthly: { version: 1, widgets: [] } });
  HTMLDialogElement.prototype.showModal = vi.fn(function (this: HTMLDialogElement) {
    this.open = true;
  });
  HTMLDialogElement.prototype.close = vi.fn();
  open('monthly');
  await screen.findByText(/还没有小组件/);
  click(/打开日历/);
  click('2024-01-12');
  expect(nav.pushTarget).toHaveBeenCalledWith(
    expect.objectContaining({ params: expect.objectContaining({ date: '2024-01-12' }) }),
  );
  expect(activity).not.toHaveBeenCalled();
});
it('keeps the current date on the daily widget after a jump and opens the source', async () => {
  const { open, nav } = setup();
  open('daily');
  await screen.findByText('出发');
  click('打开日记');
  expect(nav.pushTarget).toHaveBeenCalledWith({
    targetId: 'diary.day',
    params: { date: formatLocalDateKey(new Date(2024, 0, 3)), initialMode: 'read' },
  });
});

it('closes the day drill-down when switching to a different period', async () => {
  const { nav } = setup({ daily: { version: 1, widgets: [] } });
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <WidgetRegistry.Provider value={appCatalog.widgets}>
        <ReportPage
          params={{ period: 'daily', date: '2024-01-03', from: { period: 'weekly', date: '2024-01-05' } }}
          nav={{ ...nav, canGoBack: true }}
        />
      </WidgetRegistry.Provider>
    </QueryClientProvider>,
  );
  await screen.findByText(/还没有小组件/);
  click('月回顾');
  expect(nav.goBack).toHaveBeenCalledOnce();
  expect(nav.replaceTarget).toHaveBeenCalledWith({
    targetId: 'report.view',
    params: { period: 'monthly', date: '2024-01-03' },
  });
});

it('keeps drill-down for the lifetime of the visit even after query eviction', async () => {
  const { nav, open } = setup();
  const first = open('weekly');
  fireEvent.click(await screen.findByRole('button', { name: '展开工作' }));
  expect(screen.getByText('Editor')).toBeVisible();
  first.unmount();
  // A new query client simulates returning after all cached data has expired.
  const back = open('weekly');
  await screen.findByRole('img', { name: '活跃时长旭日图' });
  expect(screen.getByText('Editor')).toBeVisible();
  back.unmount();
  nav.visitKey = {};
  open('weekly');
  expect(await screen.findByRole('button', { name: '展开工作' })).toBeVisible();
});
