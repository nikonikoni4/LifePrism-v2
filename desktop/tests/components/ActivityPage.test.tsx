import { QueryClientProvider } from '@tanstack/react-query';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ActivityCommand } from '@bridge/activity';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { ActivityPage } from '@renderer/features/activity/ActivityPage';
// Load the real chart dependencies before timing lazy view interactions in jsdom.
import '@renderer/features/activity/Overview';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { dateKey } from '@renderer/features/activity/data';
import { loadTrend, shiftDay } from '@renderer/features/activity/dashboardData';
import { requestActivity } from '@renderer/platform/activityAdapter';

vi.mock('@renderer/platform/activityAdapter', () => ({ requestActivity: vi.fn() }));
const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  vi.restoreAllMocks();
  vi.resetAllMocks();
});
const ready = () => useBackendStatusStore.setState({ status: { ...initial, state: 'ready' } });
const show = () =>
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <ActivityPage
        params={{}}
        nav={{
          visitId: 'test',
          canGoBack: false,
          backLabel: null,
          pushTarget: vi.fn(),
          replaceTarget: vi.fn(),
          goBack: vi.fn(),
          selectSpace: vi.fn(),
        }}
      />
    </QueryClientProvider>,
  );

describe('Computer activity', () => {
  it('waits for a ready backend on cold start', async () => {
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    expect(requestActivity).not.toHaveBeenCalled();
    act(ready);
    await waitFor(() => expect(requestActivity).toHaveBeenCalledWith({ kind: 'categories' }));
  });
  it('opens all five Chinese sections locally and keeps the review and mapping filters separate', async () => {
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    const nav = screen.getByRole('navigation');
    const tabs = Array.from(nav.querySelectorAll('button'));
    expect(tabs.map((tab) => tab.title)).toEqual(['概览', '时间线', '分类设置', '数据审核', '映射缓存']);
    const go = (title: string) => {
      const tab = screen.getByTitle(title);
      fireEvent.click(tab);
      expect(tab.getAttribute('aria-current')).toBe('page');
    };
    fireEvent.click(screen.getByTitle('收起侧栏'));
    expect(screen.getByRole('button', { name: '映射缓存' })).toBeTruthy();
    go('分类设置');
    await screen.findByText('新建主分类');
    go('数据审核');
    const search = await screen.findByPlaceholderText('搜索应用名称或窗口标题…');
    fireEvent.change(search, { target: { value: '仅用于审核' } });
    go('映射缓存');
    await waitFor(() =>
      expect(requestActivity).toHaveBeenCalledWith(
        expect.objectContaining({
          kind: 'mappings',
          data: expect.objectContaining({ search: '' }),
        }),
      ),
    );
    go('概览');
    await screen.findByText('当天暂无活动记录');
    expect(screen.queryByText('待办')).toBeNull();
    const day = screen.getByLabelText('概览日期') as HTMLInputElement;
    const today = dateKey(new Date());
    expect(day.value).toBe(today);
    fireEvent.click(screen.getByLabelText('前一天'));
    expect(day.value).toBe(shiftDay(today, -1));
    go('时间线');
    await screen.findByText('缩略图');
  });

  it('renders the daily chart, filters the activity summary and ranks windows without changing their titles', async () => {
    ready();
    const at = (hour: number) => {
      const d = new Date();
      d.setHours(hour, 0, 0, 0);
      return d.toISOString();
    };
    const item = {
      id: 'one',
      app: 'Code',
      title: 'Readme.md',
      started_at: at(8),
      ended_at: at(9),
      category_id: 'work',
      subcategory_id: null,
      app_description: null,
    };
    const items = [
      item,
      { ...item, id: 'two', title: 'Notes.md', category_id: null, started_at: at(9), ended_at: at(11) },
    ];
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories'
        ? [{ id: 'work', name: '工作', parent_id: null, color: '#3344aa', enabled: true }]
        : { items, total: items.length },
    );
    show();
    fireEvent.click(screen.getByTitle('概览'));
    await screen.findByText('时间概览', {}, { timeout: 4000 });
    expect(screen.getByText('常用应用')).toBeTruthy();
    expect(screen.getByText('常用窗口')).toBeTruthy();
    expect(screen.getByText('Readme.md')).toBeTruthy();
    expect(screen.getByText('Notes.md')).toBeTruthy();
    const today = dateKey(new Date());
    expect(screen.getByTitle(today + ' · 3小时')).toBeTruthy();
    fireEvent.change(screen.getByLabelText('按分类筛选活动摘要'), { target: { value: 'work' } });
    expect(screen.getByTitle(today + ' · 1小时')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: '工作' }));
    expect(screen.getByText('「工作」的时间分布')).toBeTruthy();
    fireEvent.click(screen.getByTitle('返回概览'));
    expect(screen.getByText('时间概览')).toBeTruthy();
  });

  it('splits trend totals at local midnight and reads additional pages without caching titles', async () => {
    const entry = {
      id: 'cross',
      category_id: 'cat-work',
      subcategory_id: 'sub-work',
      app: 'Editor',
      title: '窗口标题',
      app_description: null,
      started_at: new Date(2026, 11, 16, 23, 50).toISOString(),
      ended_at: new Date(2026, 11, 17, 0, 20).toISOString(),
    };
    vi.mocked(requestActivity)
      .mockResolvedValueOnce({ items: [entry], total: 2 })
      .mockResolvedValueOnce({
        items: [
          {
            ...entry,
            id: 'next',
            started_at: entry.ended_at,
            ended_at: new Date(2026, 11, 17, 0, 30).toISOString(),
            category_id: null,
            subcategory_id: null,
          },
        ],
        total: 2,
      });
    const trend = await loadTrend('2026-12-16', '2026-12-17', new AbortController().signal);
    expect(trend).toEqual({
      '2026-12-16': { total: 600, 'cat-work': 600, 'sub-work': 600 },
      '2026-12-17': { total: 1800, 'cat-work': 1200, 'sub-work': 1200 },
    });
  });

  it('requires confirmation, keeps failed deletes visible, refreshes totals and removes only one matching window', async () => {
    ready();
    Object.defineProperty(HTMLDialogElement.prototype, 'showModal', {
      configurable: true,
      value: function (this: HTMLDialogElement) {
        this.open = true;
      },
    });
    Object.defineProperty(HTMLDialogElement.prototype, 'close', {
      configurable: true,
      value: function (this: HTMLDialogElement) {
        this.open = false;
      },
    });
    const stamp = (minute: number) => {
      const date = new Date();
      date.setHours(11, minute, 0, 0);
      return date.toISOString();
    };
    let rows = [0, 30].map((minute, i) => ({
      id: 'row' + i,
      app: 'Code',
      title: 'Test',
      started_at: stamp(minute),
      ended_at: stamp(minute + 20),
      category_id: 'work',
      subcategory_id: null,
      app_description: null,
    }));
    let fails = true;
    const remove = vi.fn();
    vi.mocked(requestActivity).mockImplementation(async (cmd: ActivityCommand) => {
      if (cmd.kind === 'categories')
        return [{ id: 'work', name: '工作', parent_id: null, color: '#3344aa', enabled: true }];
      if (cmd.kind === 'remove') {
        remove(cmd.data.ids);
        if (fails) throw new Error('删除失败');
        rows = rows.filter((x) => !cmd.data.ids.includes(x.id));
        return null;
      }
      return { items: rows, total: rows.length };
    });
    show();
    fireEvent.click(await screen.findByText('40分钟'));
    expect(screen.queryByText('删除活动')).toBeNull();
    fireEvent.click(screen.getByText('缩略图'));
    fireEvent.click(screen.getByRole('button', { name: 'Code Test 11:00:00' }));
    fireEvent.click(screen.getByText('删除活动'));
    fireEvent.click(screen.getByText('取消'));
    expect(remove).not.toHaveBeenCalled();
    fireEvent.click(screen.getByText('删除活动'));
    fireEvent.click(screen.getByText('确认删除'));
    await screen.findByText('删除失败');
    expect(screen.getAllByRole('button', { name: /Code Test/ })).toHaveLength(2);
    fails = false;
    fireEvent.click(screen.getByText('确认删除'));
    await waitFor(() => expect(screen.queryByText('删除活动')).toBeNull());
    expect(remove).toHaveBeenLastCalledWith(['row0']);
    expect(screen.getAllByRole('button', { name: /Code Test/ })).toHaveLength(1);
    fireEvent.click(screen.getByText('缩略图'));
    await screen.findByText('20分钟');
    expect(screen.queryByText('40分钟')).toBeNull();
  });
});
