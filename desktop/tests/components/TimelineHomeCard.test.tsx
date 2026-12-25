import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { HomeCommand, Widget } from '@bridge/home';
import type { ActivityEntry, Category } from '@bridge/activity';
import type { TimeBlockDto } from '@bridge/timeBlocks';
import type { DesktopBridgeApi } from '@bridge/types';
import { appCatalog } from '@renderer/app/catalog';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { WidgetRegistry } from '@renderer/shared/widgets';
import HomePage from '@renderer/spaces/home/HomePage';

const initial = useBackendStatusStore.getState().status;

afterEach(() => {
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  delete window.lifeprism;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

function renderTimelineHome(opts: {
  widgets?: Widget[];
  blocks?: TimeBlockDto[];
  logs?: ActivityEntry[];
  categories?: Category[];
} = {}) {
  const widgets: Widget[] = opts.widgets ?? [
    { id: 'activity.timeline', kind: 'activity.timeline', size: 'm' },
  ];
  const pushTarget = vi.fn();
  const home = vi.fn(async (cmd: HomeCommand) =>
    cmd.action === 'load' ? { version: 1, widgets } : cmd.layout,
  );
  const activity = vi.fn(async ({ kind }: { kind: string }) =>
    kind === 'categories'
      ? (opts.categories ?? [])
      : { total: (opts.logs ?? []).length, items: opts.logs ?? [] },
  );
  const timeBlocks = vi.fn(async () => ({ items: opts.blocks ?? [] }));

  window.lifeprism = {
    home,
    activity,
    timeBlocks,
    diary: { list: async () => [] },
    mood: { listEntries: async () => [] },
    records: { load: async () => ({ types: [], entries: [] }) },
  } as unknown as DesktopBridgeApi;

  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'test' } });
  const queryClient = createAppQueryClient();
  render(
    <QueryClientProvider client={queryClient}>
      <WidgetRegistry.Provider value={appCatalog.widgets}>
        <HomePage
          params={{}}
          nav={{
            visitId: 'visit-1',
            canGoBack: false,
            backLabel: null,
            pushTarget,
            replaceTarget: vi.fn(),
            goBack: vi.fn(),
            selectSpace: vi.fn(),
          }}
        />
      </WidgetRegistry.Provider>
    </QueryClientProvider>,
  );
  return { home, pushTarget };
}

describe('TimelineHomeCard (Scheme A registered Home widget)', () => {
  it('renders dual-track recent 4h slice, navigates to timeline on click, and stays inert in edit mode', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    vi.setSystemTime(new Date(2026, 11, 25, 21, 35, 0));

    const { pushTarget, home } = renderTimelineHome({
      blocks: [
        {
          id: 'tb-1',
          content: '专注写代码',
          started_at: new Date(2026, 11, 25, 20, 0).toISOString(),
          ended_at: new Date(2026, 11, 25, 21, 30).toISOString(),
          color: '#c4b5fd',
          created_at: new Date(2026, 11, 25, 20, 0).toISOString(),
          updated_at: new Date(2026, 11, 25, 20, 0).toISOString(),
          instance_id: 'test',
          sync_seq: 1,
        },
      ],
      categories: [{ id: 'cat-work', name: '开发', color: '#5B8FF9', enabled: true, parent_id: null }],
      logs: [
        {
          id: 'log-1',
          app: 'Code.exe',
          app_description: null,
          title: 'LifePrism',
          started_at: new Date(2026, 11, 25, 20, 5).toISOString(),
          ended_at: new Date(2026, 11, 25, 20, 50).toISOString(),
          category_id: 'cat-work',
          subcategory_id: null,
        },
      ],
    });

    const card = await screen.findByRole('region', { name: '时间线' });
    expect(within(card).getByText('18:00 – 21:35')).toBeVisible();
    expect(await within(card).findByText('专注写代码')).toBeVisible();
    expect(within(card).getByText('开发')).toBeVisible();

    fireEvent.click(within(card).getByRole('button', { name: '查看完整时间线' }));
    expect(pushTarget).toHaveBeenCalledWith({
      targetId: 'activity.home',
      params: { initialPage: 'timeline', day: '2026-12-25' },
    });

    // Can remove & re-add via registered widget library
    fireEvent.click(screen.getByRole('button', { name: '编辑首页' }));
    fireEvent.click(screen.getByRole('button', { name: '移除时间线' }));
    fireEvent.click(screen.getByRole('button', { name: '添加组件' }));
    fireEvent.click(screen.getByRole('button', { name: '添加时间线' }));
    fireEvent.click(screen.getByRole('button', { name: '完成' }));

    await screen.findByRole('button', { name: '编辑首页' });
    expect(home).toHaveBeenLastCalledWith(
      expect.objectContaining({
        action: 'save',
        layout: expect.objectContaining({
          widgets: [expect.objectContaining({ kind: 'activity.timeline', size: 'm' })],
        }),
      }),
    );
  });

  it('shows compact empty state when no records exist in the recent 4h window', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    vi.setSystemTime(new Date(2026, 11, 25, 21, 35, 0));

    renderTimelineHome({
      blocks: [
        {
          id: 'tb-morning',
          content: '清晨散步',
          started_at: new Date(2026, 11, 25, 7, 0).toISOString(),
          ended_at: new Date(2026, 11, 25, 8, 0).toISOString(),
          color: '#bbf7d0',
          created_at: new Date(2026, 11, 25, 7, 0).toISOString(),
          updated_at: new Date(2026, 11, 25, 7, 0).toISOString(),
          instance_id: 'test',
          sync_seq: 1,
        },
      ],
    });

    expect(await screen.findByText('近 4 小时暂无记录')).toBeVisible();
    expect(screen.queryByText('清晨散步')).toBeNull();
  });
});
