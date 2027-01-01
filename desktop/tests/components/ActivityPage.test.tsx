import { QueryClientProvider } from '@tanstack/react-query';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { activityCommand, type ActivityCommand } from '@bridge/activity';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { ActivityPage } from '@renderer/features/activity/ActivityPage';
// Load the real chart dependencies before timing lazy view interactions in jsdom.
import '@renderer/features/activity/Overview';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { dateKey } from '@renderer/features/activity/data';
import { loadTrend, shiftDay } from '@renderer/features/activity/dashboardData';
import { requestActivity } from '@renderer/platform/activityAdapter';
import { requestTimeBlocks } from '@renderer/platform/timeBlocksAdapter';
import type { TimeBlockDto, TimeBlocksCommand } from '@bridge/timeBlocks';

vi.mock('@renderer/platform/activityAdapter', () => ({ requestActivity: vi.fn() }));
vi.mock('@renderer/platform/timeBlocksAdapter', () => ({ requestTimeBlocks: vi.fn() }));
const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  vi.useRealTimers();
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  vi.restoreAllMocks();
  vi.resetAllMocks();
});
const ready = () => {
  vi.mocked(requestTimeBlocks).mockImplementation(async (cmd: TimeBlocksCommand) =>
    cmd.kind === 'list' ? { items: [], total: 0 } : null,
  );
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready' } });
};
const show = (pushTarget = vi.fn()) =>
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <ActivityPage
        params={{}}
        nav={{
          visitId: 'test',
          canGoBack: false,
          backLabel: null,
          pushTarget,
          replaceTarget: vi.fn(),
          goBack: vi.fn(),
          selectSpace: vi.fn(),
        }}
      />
    </QueryClientProvider>,
  );

describe('Computer activity', () => {
  it('opens a valid time range without hovering and guards unsaved text', async () => {
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    fireEvent.click(await screen.findByRole('button', { name: '添加时段' }));
    const dialog = screen.getByRole('dialog', { name: '新建时段记录' });
    expect(dialog.tagName).toBe('DIALOG');
    expect(dialog).toHaveAttribute('open');
    const field = within(dialog).getByPlaceholderText('输入活动描述...');
    expect((within(dialog).getByLabelText('开始时间') as HTMLInputElement).value <
      (within(dialog).getByLabelText('结束时间') as HTMLInputElement).value).toBe(true);
    fireEvent.change(field, { target: { value: '改到一半' } });
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    try {
      fireEvent.keyDown(window, { key: 'Escape' });
      expect(confirm).toHaveBeenCalled();
      expect(field).toHaveValue('改到一半');
      expect(window.dispatchEvent(new Event('lifeprism-before-navigation', { cancelable: true }))).toBe(false);
      expect(field).toHaveValue('改到一半');
      confirm.mockReturnValue(true);
      fireEvent.click(within(dialog).getByRole('button', { name: '取消' }));
      expect(dialog).not.toBeInTheDocument();
    } finally {
      confirm.mockRestore();
    }
  });

  it('waits for a ready backend on cold start', async () => {
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    expect(requestActivity).not.toHaveBeenCalled();
    act(ready);
    await waitFor(() => expect(requestActivity).toHaveBeenCalledWith({ kind: 'categories' }));
  });
  it('keeps the timeline controls on empty days and only offers collection settings in the overview', async () => {
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    const pushTarget = vi.fn();
    show(pushTarget);
    const target = { targetId: 'settings.home', params: { activitySettings: true } };
    expect(await screen.findByRole('group', { name: '活动时段' })).toBeVisible();
    expect(screen.queryByRole('button', { name: '活动采集设置' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: '概览' }));
    await screen.findByText('当天暂无活动记录');
    expect(screen.queryByText('暂无数据')).not.toBeInTheDocument();
    expect(screen.queryByLabelText('30 天活动趋势')).not.toBeInTheDocument();
    expect(screen.queryByTitle(/尚未到来/)).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: '活动采集设置' }));
    expect(pushTarget).toHaveBeenCalledTimes(1);
    expect(pushTarget).toHaveBeenLastCalledWith(target);
    fireEvent.click(screen.getByLabelText('前一天'));
    expect(screen.queryByRole('button', { name: '活动采集设置' })).not.toBeInTheDocument();
    fireEvent.click(await screen.findByRole('button', { name: '回到今天' }));
    expect(await screen.findByRole('button', { name: '活动采集设置' })).toBeVisible();
  });

  it('opens all five Chinese sections locally and keeps the review and mapping filters separate', async () => {
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    const nav = screen.getByRole('navigation');
    const tabs = Array.from(nav.querySelectorAll('button'));
    expect(tabs.map((tab) => tab.title)).toEqual(['概览', '时间线', '分类设置', '数据审核', '分类映射']);
    const go = (title: string) => {
      const tab = screen.getByTitle(title);
      fireEvent.click(tab);
      expect(tab.getAttribute('aria-current')).toBe('page');
    };
    fireEvent.click(screen.getByTitle('收起侧栏'));
    expect(screen.getByRole('button', { name: '分类映射' })).toBeTruthy();
    go('分类设置');
    await screen.findByText('新建主分类');
    go('数据审核');
    const search = await screen.findByPlaceholderText('搜索应用名称或窗口标题…');
    fireEvent.change(search, { target: { value: '仅用于审核' } });
    go('分类映射');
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
    expect(await screen.findByRole('group', { name: '活动时段' })).toBeVisible();
    expect(screen.getByRole('button', { name: '缩略图' })).toHaveAttribute('aria-pressed', 'true');
    const date = screen.getByLabelText('时间线日期') as HTMLInputElement;
    const previous = date.value;
    fireEvent.click(screen.getByRole('button', { name: '前一天' }));
    expect(date.value).not.toBe(previous);
    expect(await screen.findByRole('group', { name: '活动时段' })).toBeVisible();
    expect(screen.getByRole('button', { name: '活动明细' })).toBeEnabled();
    expect(screen.queryByText('当天暂无电脑活动')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: '后一天' }));
    expect(date.value).toBe(previous);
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
    const chart = within(screen.getByRole('group', { name: '30 天活动趋势' }));
    const bars = chart.getAllByRole('button');
    expect(bars).toHaveLength(30);
    expect(bars[0]?.title).toMatch(new RegExp('^' + shiftDay(today, -29)));
    expect(bars.at(-1)).toBe(screen.getByTitle(today + ' · 3小时'));
    expect(bars.every((b) => !b.hasAttribute('disabled'))).toBe(true);
    expect(bars.filter((b) => b.tabIndex === 0)).toEqual([bars.at(-1)]);
    fireEvent.keyDown(bars.at(-1)!, { key: 'ArrowLeft' });
    expect(bars.at(-2)).toHaveFocus();
    expect(bars.filter((b) => b.tabIndex === 0)).toEqual([bars.at(-2)]);
    expect(screen.getByText(bars.at(-2)!.title)).toBeInTheDocument();
    fireEvent.keyDown(bars.at(-2)!, { key: 'Home' });
    expect(bars[0]).toHaveFocus();
    fireEvent.keyDown(bars[0]!, { key: 'End' });
    expect(bars.at(-1)).toHaveFocus();
    fireEvent.change(screen.getByLabelText('按分类筛选活动摘要'), { target: { value: 'work' } });
    expect(screen.getByTitle(today + ' · 1小时')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: '工作' }));
    expect(screen.getByText('「工作」的时间分布')).toBeTruthy();
    fireEvent.click(screen.getByTitle('返回概览'));
    expect(screen.getByText('时间概览')).toBeTruthy();
  });

  it('keeps hours and minutes in the chart, with a way back only after drilling in', async () => {
    ready();
    const at = (hour: number, minute: number) => {
      const date = new Date();
      date.setHours(hour, minute, 0, 0);
      return date.toISOString();
    };
    const entry = {
      id: 'reading',
      app: 'Reader',
      title: 'Reading',
      category_id: 'study',
      subcategory_id: null,
      app_description: null,
      started_at: at(8, 0),
      ended_at: at(9, 10),
    };
    const items = [
      entry,
      { ...entry, id: 'other', category_id: null, started_at: at(9, 10), ended_at: at(9, 35) },
    ];
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories'
        ? [{ id: 'study', name: '学习', parent_id: null, color: '#246abb', enabled: true }]
        : { items, total: items.length },
    );
    show();
    fireEvent.click(screen.getByTitle('概览'));
    await screen.findByText('时间概览', {}, { timeout: 4000 });
    const root = () => screen.getByRole('img', { name: '时间概览 · 1小时35分' });
    expect(root()).toHaveTextContent('1小时35分');
    expect(screen.queryByTitle('返回概览')).not.toBeInTheDocument();
    const study = screen.getByRole('button', { name: '学习' });
    expect(study).toHaveAccessibleDescription('1小时10分');
    fireEvent.click(study);
    expect(screen.getByRole('img', { name: '学习 · 1小时10分' })).toHaveTextContent('1小时10分');
    fireEvent.click(screen.getByRole('button', { name: '返回概览' }));
    expect(root()).toBeInTheDocument();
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

  it('keeps the inspector open across view changes until explicitly closed', async () => {
    ready();
    const start = new Date();
    start.setHours(11, 0, 0, 0);
    const item = {
      id: 'row', app: 'Code', title: 'Test', category_id: 'work',
      subcategory_id: null, app_description: null, started_at: start.toISOString(),
      ended_at: new Date(start.getTime() + 1200000).toISOString(),
    };
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories'
        ? [{ id: 'work', name: '工作', parent_id: null, color: '#3344aa', enabled: true }]
        : { items: [item], total: 1 },
    );
    show();
    const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }));
    const inspector = () => screen.queryByRole('region', { name: '所选活动详情' });
    const hour = await screen.findByRole('button', { name: /11:00.*12:00.*工作.*20分钟/ });
    expect(inspector()).toBeNull();
    fireEvent.click(hour);
    const panel = screen.getByRole('region', { name: '所选活动详情' });
    await within(panel).findByText('时段内的活动分布');
    click('活动明细');
    expect(inspector()).toBe(panel);
    expect(within(panel).getByText('时段概览')).toBeVisible();
    click('缩略图');
    expect(screen.getByRole('button', { name: /11:00.*12:00.*工作/ })).toHaveAttribute('aria-pressed', 'true');
    click('关闭时段概览');
    expect(inspector()).toBeNull();
    click('活动明细');
    expect(inspector()).toBeNull();
    click('Code Test 11:00:00');
    click('缩略图');
    expect(inspector()).toBe(panel);
    expect(within(panel).getByRole('heading', { name: 'Test' })).toBeVisible();
    fireEvent.change(screen.getByLabelText('缩略图时间间隔'), { target: { value: '2' } });
    click('活动明细');
    fireEvent.change(screen.getByLabelText('忽略短于多少分钟的活动'), { target: { value: '30' } });
    expect(within(panel).getByRole('heading', { name: 'Test' })).toBeVisible();
    click('前一天');
    expect(inspector()).toBe(panel);
    expect(within(panel).queryByRole('heading', { name: 'Test' })).toBeNull();
    click('关闭活动详情');
    expect(inspector()).toBeNull();
  });

  it('requires confirmation, keeps failed deletes visible, refreshes totals and removes only one matching window', async () => {
    ready();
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
    const block = await screen.findByRole('button', { name: /11:00.*12:00.*工作.*40分钟/ });
    expect(block.tagName).toBe('BUTTON');
    expect(block).toHaveAttribute('aria-pressed', 'false');
    fireEvent.click(await screen.findByText('40分钟'));
    expect(block).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByRole('region', { name: '所选活动详情' })).toBeVisible();
    expect(screen.queryByText('删除活动')).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: '活动明细' }));
    expect(screen.getByRole('button', { name: '活动明细' })).toHaveAttribute('aria-pressed', 'true');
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

  it('sends an empty sync range as all history when reviewing an activity classification', async () => {
    ready();
    const date = new Date();
    date.setHours(11, 0, 0, 0);
    const row = {
      id: 'row0',
      app: 'Code',
      title: 'Test',
      started_at: date.toISOString(),
      ended_at: new Date(date.getTime() + 1200000).toISOString(),
      category_id: 'work',
      subcategory_id: null,
      app_description: null,
    };
    const commands: ActivityCommand[] = [];
    vi.mocked(requestActivity).mockImplementation(async (cmd: ActivityCommand) => {
      if (cmd.kind === 'categories')
        return [
          { id: 'work', name: '工作', parent_id: null, color: '#3344aa', enabled: true },
          { id: 'study', name: '学习', parent_id: null, color: '#33aa44', enabled: true },
        ];
      if (cmd.kind === 'labels' || cmd.kind === 'editMappings') {
        commands.push(cmd);
        return null;
      }
      return { items: [row], total: 1 };
    });
    show();
    fireEvent.click(screen.getByTitle('数据审核'));
    await waitFor(() => expect(requestActivity).toHaveBeenCalled());
    const change = await screen.findByTitle('修改并选择是否更新映射');
    expect(screen.getByRole('combobox', { name: 'Code Test 的主分类' })).toBeEnabled();
    expect(screen.getByRole('combobox', { name: 'Code Test 的子分类' })).toBeEnabled();
    const selectRow = screen.getByRole('checkbox', { name: '选择 Code Test' });
    fireEvent.click(selectRow);
    const batch = screen.getByRole('group', { name: '批量操作' });
    expect(within(batch).getByRole('status')).toHaveTextContent('已选择 1 项');
    fireEvent.click(within(batch).getByRole('button', { name: '取消选择' }));
    expect(selectRow).not.toBeChecked();
    expect(batch).not.toBeInTheDocument();
    fireEvent.click(change);
    fireEvent.change(screen.getByLabelText('主分类'), { target: { value: 'study' } });
    fireEvent.click(screen.getByLabelText('同步同类历史活动分类'));
    fireEvent.click(screen.getByRole('button', { name: '保存修改' }));
    await waitFor(() => expect(commands).toHaveLength(1));
    expect(commands[0]).toMatchObject({
      kind: 'labels',
      data: { target: { category_id: 'study', subcategory_id: null }, sync: { start: null, end: null } },
    });
    expect(activityCommand.safeParse(commands[0]).success).toBe(true);
  });

  it('shows a date-range dialog when saving a timeline classification change', async () => {
    ready();
    const date = new Date();
    date.setHours(11, 0, 0, 0);
    const row = {
      id: 'row0',
      app: 'Code',
      title: 'Test',
      started_at: date.toISOString(),
      ended_at: new Date(date.getTime() + 1200000).toISOString(),
      category_id: 'work',
      subcategory_id: null,
      app_description: null,
    };
    const commands: ActivityCommand[] = [];
    vi.mocked(requestActivity).mockImplementation(async (cmd: ActivityCommand) => {
      if (cmd.kind === 'categories')
        return [
          { id: 'work', name: '工作', parent_id: null, color: '#3344aa', enabled: true },
          { id: 'study', name: '学习', parent_id: null, color: '#33aa44', enabled: true },
        ];
      if (cmd.kind === 'labels') {
        commands.push(cmd);
        return null;
      }
      return { items: [row], total: 1 };
    });
    show();
    fireEvent.click(await screen.findByRole('button', { name: '活动明细' }));
    const event = await screen.findByRole('button', { name: 'Code Test 11:00:00' });
    fireEvent.click(event);
    const category = screen.getByRole('button', { name: '学习' });
    fireEvent.click(category);
    expect(category).toHaveAttribute('aria-pressed', 'true');
    expect(event).toHaveAttribute('aria-pressed', 'true');
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    try {
      fireEvent.click(screen.getByRole('button', { name: '缩略图' }));
      expect(confirm).not.toHaveBeenCalled();
      expect(category).toHaveAttribute('aria-pressed', 'true');
      fireEvent.click(screen.getByRole('button', { name: /11:00.*12:00.*工作/ }));
      fireEvent.click(screen.getByRole('button', { name: '关闭活动详情' }));
      fireEvent.click(screen.getByRole('button', { name: '前一天' }));
      fireEvent.click(screen.getByRole('button', { name: '概览' }));
      expect(window.dispatchEvent(new Event('lifeprism-before-navigation', { cancelable: true }))).toBe(false);
      expect(confirm).toHaveBeenCalledTimes(5);
      expect(category).toHaveAttribute('aria-pressed', 'true');
      expect(screen.getByRole('region', { name: '所选活动详情' })).toBeVisible();
    } finally {
      confirm.mockRestore();
    }
    fireEvent.click(screen.getByRole('button', { name: '保存修改' }));
    const dialog = await screen.findByRole('dialog', { name: '修改 1 条活动' });
    fireEvent.click(within(dialog).getByLabelText('同步同类历史活动分类'));
    fireEvent.click(within(dialog).getByRole('button', { name: '保存修改' }));
    await waitFor(() => expect(commands).toHaveLength(1));
    expect(commands[0]).toMatchObject({
      kind: 'labels',
      data: {
        ids: ['row0'],
        target: { category_id: 'study', subcategory_id: null },
        sync: { start: null, end: null },
      },
    });
  });

  it.each([
    ['arrives from yesterday', new Date(2026, 11, 20, 23, 45, 0, 123), new Date(2026, 11, 21, 9, 30, 0, 123)],
    ['ends at midnight', new Date(2026, 11, 21, 21, 15, 0, 123), new Date(2026, 11, 22, 0, 0, 0, 0)],
    ['continues tomorrow', new Date(2026, 11, 21, 23, 45, 0, 123), new Date(2026, 11, 22, 1, 30, 0, 123)],
  ] as const)('keeps exact endpoints for a color-only change when a block %s', async (_, start, end) => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(2026, 11, 21, 14, 23, 47));
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    const row: TimeBlockDto = {
      id: 'crossing', content: '夜车',
      started_at: start.toISOString().replace('.123Z', '.123456Z'),
      ended_at: end.toISOString().replace('.123Z', '.123456Z'),
      color: '#bfdbfe', sync_seq: 7, instance_id: 'win#test',
      created_at: start.toISOString(), updated_at: start.toISOString(),
    };
    const updates: TimeBlocksCommand[] = [];
    vi.mocked(requestTimeBlocks).mockImplementation(async (cmd) => {
      if (cmd.kind === 'list') return { items: [row], total: 1 };
      if (cmd.kind === 'update') updates.push(cmd);
      return row;
    });
    show();
    fireEvent.click(await screen.findByRole('button', { name: '时段记录 夜车' }));
    const form = within(await screen.findByRole('dialog', { name: '编辑时段记录' }));
    fireEvent.click(form.getByRole('button', { name: '颜色 薄荷绿' }));
    fireEvent.click(form.getByRole('button', { name: '保存' }));
    await waitFor(() => expect(updates).toHaveLength(1));
    expect(updates[0]).toMatchObject({
      kind: 'update',
      data: {
        id: row.id, started_at: row.started_at, ended_at: row.ended_at,
        expected_sync_seq: 7, expected_instance_id: row.instance_id,
      },
    });
  });

  it('proposes a valid end when the selected time is later than the current clock', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(2026, 11, 21, 12, 33, 0));
    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    show();
    fireEvent.click(await screen.findByLabelText('前一天'));
    const rail = await screen.findByTestId('time-blocks-label-area');
    fireEvent.mouseMove(rail, { clientX: 70, clientY: 1500 });
    fireEvent.click(await screen.findByRole('button', { name: '在 15:00 添加时段记录' }));
    const dialog = within(screen.getByRole('dialog', { name: '新建时段记录' }));
    expect(dialog.getByLabelText('开始时间')).toHaveValue('15:00');
    expect(dialog.getByLabelText('结束时间')).toHaveValue('15:30');
  });

  it('uses 时间 as space heading and supports creating, editing, and deleting 时段记录 on the timeline', async () => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(2026, 11, 21, 14, 23, 47, 0));

    ready();
    vi.mocked(requestActivity).mockImplementation(async (cmd) =>
      cmd.kind === 'categories' ? [] : { items: [], total: 0 },
    );
    let stored: TimeBlockDto[] = [];
    let lastCreatePayload: { started_at: string; ended_at: string } | null = null;
    vi.mocked(requestTimeBlocks).mockImplementation(async (cmd: TimeBlocksCommand) => {
      if (cmd.kind === 'list') return { items: stored, total: stored.length };
      if (cmd.kind === 'create') {
        lastCreatePayload = { started_at: cmd.data.started_at, ended_at: cmd.data.ended_at };
        const created: TimeBlockDto = {
          id: 'tb-1',
          content: cmd.data.content,
          started_at: cmd.data.started_at,
          ended_at: cmd.data.ended_at,
          color: cmd.data.color.toLowerCase(),
          created_at: '2026-12-21T01:00:00.000000Z',
          updated_at: '2026-12-21T01:00:00.000000Z',
          sync_seq: 1,
          instance_id: 'win#test',
        };
        stored = [created];
        return created;
      }
      if (cmd.kind === 'update') {
        const prev = stored[0]!;
        const next: TimeBlockDto = {
          ...prev,
          content: cmd.data.content ?? prev.content,
          color: cmd.data.color?.toLowerCase() ?? prev.color,
          sync_seq: prev.sync_seq + 1,
        };
        stored = [next];
        return next;
      }
      stored = [];
      return null;
    });

    show();
    expect(screen.getByText('时间')).toBeInTheDocument();
    expect(screen.queryByText('电脑监控')).toBeNull();
    expect(screen.getByRole('button', { name: '添加时段' })).toBeEnabled();

    // Navigate to yesterday (2026-12-20) while wall-clock is 2026-12-21 14:23:47
    fireEvent.click(await screen.findByLabelText('前一天'));
    expect(await screen.findByText('2026年12月20日')).toBeInTheDocument();

    // The rail still supports the precise pointer shortcut.
    const labelArea = await screen.findByTestId('time-blocks-label-area');
    expect(labelArea).toHaveAttribute('title', '点击添加时段，或拖动选择时间范围');

    // Hover in the left label column at y=950 (09:30 with 100px/h) -> small HH:MM + pill appears
    vi.spyOn(labelArea, 'getBoundingClientRect').mockReturnValue({
      x: 64,
      y: 0,
      top: 0,
      left: 64,
      width: 80,
      height: 2400,
      right: 144,
      bottom: 2400,
      toJSON: () => ({}),
    });
    fireEvent.mouseMove(labelArea, { clientX: 80, clientY: 950 });
    const hoverAddBtn = await screen.findByRole('button', { name: '在 09:30 添加时段记录' });
    expect(hoverAddBtn).toHaveTextContent('09:30');
    expect(screen.queryByText(/移动到此处/)).toBeNull();

    // Click hover capsule -> opens simplified 3-field modal with clicked 09:30 -> current HH:MM (14:23) on viewed day 2026-12-20
    fireEvent.click(hoverAddBtn);
    const createDialog = await screen.findByRole('dialog', { name: '新建时段记录' });
    expect(within(createDialog).queryByText('绑定待办')).toBeNull();
    expect(within(createDialog).queryByText('子分类')).toBeNull();
    expect((within(createDialog).getByLabelText('开始时间') as HTMLInputElement).value).toBe('09:30');
    expect((within(createDialog).getByLabelText('结束时间') as HTMLInputElement).value).toBe('14:23');
    fireEvent.change(within(createDialog).getByPlaceholderText('输入活动描述...'), {
      target: { value: '咖啡馆阅读' },
    });
    fireEvent.click(within(createDialog).getByRole('button', { name: '颜色 晴空青' }));
    fireEvent.click(within(createDialog).getByRole('button', { name: '保存' }));

    const blockBtn = await screen.findByRole('button', { name: '时段记录 咖啡馆阅读' });
    expect(blockBtn).toBeInTheDocument();
    // Crucial check: ended_at preserves current HH:MM:SS (14:23:47) strictly on yesterday 2026-12-20, NOT today 2026-12-21
    expect(lastCreatePayload).toEqual({
      started_at: new Date(2026, 11, 20, 9, 30, 0, 0).toISOString(),
      ended_at: new Date(2026, 11, 20, 14, 23, 47, 0).toISOString(),
    });
    const bandEl = screen.getByTestId('time-block-band-tb-1');
    expect(bandEl.style.backgroundColor).toBe('rgba(165, 243, 252, 0.5)');
    expect(bandEl.style.borderLeft).toContain('3px solid');

    // Edit existing 时段记录 via left label click
    fireEvent.click(blockBtn);
    const editDialog = await screen.findByRole('dialog', { name: '编辑时段记录' });
    fireEvent.change(within(editDialog).getByPlaceholderText('输入活动描述...'), {
      target: { value: '咖啡馆精读 ACT' },
    });
    fireEvent.click(within(editDialog).getByRole('button', { name: '保存' }));
    const editedBtn = await screen.findByRole('button', { name: '时段记录 咖啡馆精读 ACT' });
    expect(editedBtn).toBeInTheDocument();

    // Click background color band to edit and delete with two-step inline confirm
    fireEvent.click(screen.getByTestId('time-block-band-tb-1'));
    const delDialog = await screen.findByRole('dialog', { name: '编辑时段记录' });
    fireEvent.click(within(delDialog).getByRole('button', { name: '删除' }));
    fireEvent.click(within(delDialog).getByRole('button', { name: '确认删除' }));
    await waitFor(() =>
      expect(screen.queryByRole('button', { name: '时段记录 咖啡馆精读 ACT' })).toBeNull(),
    );
  });
});
