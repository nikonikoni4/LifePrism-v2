import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, RecordEntryDto, RecordLoadOptions, RecordTypeDto } from '@bridge/types';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import RecordsPage from '@renderer/features/records/RecordsPage';
import { mediaKeys } from '@renderer/features/media';

vi.mock('@renderer/features/records/Editors', () => ({
  EntryEditor: ({ item, close }: { item: { entry: RecordEntryDto }; close: () => void }) =>
    <div role="dialog">{item.entry.content_md}<button onClick={close}>返回列表</button></div>,
}));

const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  cleanup();
  vi.useRealTimers();
  useBackendStatusStore.setState({ status: initial });
  delete window.lifeprism;
});

it('waits for refreshed records before resolving a chat receipt against stale home data', async () => {
  const type: RecordTypeDto = {
    id: 'reading', name: '阅读', source_kind: 'manual', archived: false, fields: [],
    description: '', icon: 'Book', color: '#000000', sort_order: 0, sync_seq: 1,
  };
  const entry: RecordEntryDto = {
    id: 'new', type_id: type.id, source_kind: 'manual', content_md: '阅读感悟', fields: {},
    occurred_at: new Date().toISOString(), sync_seq: 2, value_snapshot: '',
  };
  const client = createAppQueryClient();
  client.setQueryData(['records', 'test', 'entry', entry.id], { types: [type], entries: [] });
  const load = vi.fn(async (options?: RecordLoadOptions) => ({
    types: [type], entries: options?.entryId ? [entry] : [{ ...entry, id: 'today', content_md: '最近的记录' }],
  }));
  window.lifeprism = {
    records: { load }, media: { list: async () => [] },
  } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'test' } });
  render(
    <QueryClientProvider client={client}>
      <RecordsPage params={{ typeId: type.id, entryId: entry.id }} nav={{
        visitId: 'test', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
        replaceTarget: vi.fn(), selectSpace: vi.fn(), goBack: vi.fn(),
      }} />
    </QueryClientProvider>,
  );
  expect(await screen.findByRole('dialog')).toHaveTextContent('阅读感悟');
  expect(load).toHaveBeenCalledWith({ entryId: entry.id });
  expect(load).toHaveBeenCalledWith(expect.objectContaining({ startTime: expect.any(String) }));
  expect(load.mock.calls.every(([options]) => options !== undefined)).toBe(true);
  fireEvent.click(screen.getByText('返回列表'));
  expect(await screen.findByText('最近的记录')).toBeInTheDocument();
  expect(screen.queryByText('阅读感悟')).toBeNull();
});

it('uses one calendar range picker instead of two native date inputs', async () => {
  const type: RecordTypeDto = {
    id: 'reading', name: '阅读', source_kind: 'manual', archived: false, fields: [],
    description: '', icon: 'Book', color: '#000000', sort_order: 0, sync_seq: 1,
  };
  const entry: RecordEntryDto = {
    id: 'today', type_id: type.id, source_kind: 'manual', content_md: '今天的记录', fields: {},
    occurred_at: new Date().toISOString(), sync_seq: 2, value_snapshot: '',
  };
  window.lifeprism = {
    records: { load: async () => ({ types: [type], entries: [entry] }) },
    media: { list: async () => [] },
  } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'calendar' } });
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <RecordsPage params={{}} nav={{
        visitId: 'calendar', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
        replaceTarget: vi.fn(), selectSpace: vi.fn(), goBack: vi.fn(),
      }} />
    </QueryClientProvider>,
  );
  expect(await screen.findByText('今天的记录')).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: /最近 7 天/ }));
  expect(document.querySelectorAll('input[type="date"]')).toHaveLength(0);
  expect(screen.getByRole('dialog', { name: '日期范围' })).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: '最近7天' }));
  expect(screen.getByRole('button', { name: '完成 · 7天' })).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: '完成 · 7天' }));
  expect(screen.getByRole('button', { name: /\d{4}-\d{2}-\d{2} – \d{4}-\d{2}-\d{2}/ })).toBeVisible();
});

function mountRecords(
  load: (options?: RecordLoadOptions) => Promise<unknown>,
  list: (input: { ownerId?: string }) => Promise<unknown> = async () => [],
  entryId?: string,
  staleMedia = false,
) {
  const client = createAppQueryClient();
  client.setDefaultOptions({ queries: { retry: false } });
  if (entryId && staleMedia) client.setQueryData(mediaKeys.owner('window', 'custom_record', entryId), []);
  window.lifeprism = { records: { load }, media: { list } } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'window' } });
  render(
    <QueryClientProvider client={client}>
      <RecordsPage params={{ entryId }} nav={{
        visitId: 'range', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
        replaceTarget: vi.fn(), selectSpace: vi.fn(), goBack: vi.fn(),
      }} />
    </QueryClientProvider>,
  );
}

const reading = {
  id: 'reading', name: '阅读', source_kind: 'manual', archived: false, fields: [],
  description: '', icon: 'Book', color: '#000000', sort_order: 0, sync_seq: 1,
} satisfies RecordTypeDto;
const note = {
  id: 'n', type_id: reading.id, source_kind: 'manual', content_md: '旧书评', fields: {},
  occurred_at: new Date().toISOString(), sync_seq: 2, value_snapshot: '',
} satisfies RecordEntryDto;

const pages = {
  field_key: 'pages', display_name: '页数', unit: '页', kind: 'integer', active: true, highlight: true,
} as const;

it('shows the current reading without redundant selectors and keeps aggregation reversible', async () => {
  const at = (hour: number) => {
    const date = new Date();
    date.setHours(hour, 10, 0, 0);
    return date.toISOString();
  };
  mountRecords(async () => ({
    types: [{ ...reading, fields: [pages] }],
    entries: [
      { ...note, id: 'a', fields: { pages: 16 }, occurred_at: at(8) },
      { ...note, id: 'b', fields: { pages: 32 }, occurred_at: at(12), content_md: '新书评' },
    ],
  }));
  await screen.findByText('旧书评');
  fireEvent.click(screen.getByRole('button', { name: '图表' }));
  expect(screen.queryByLabelText('统计类型')).toBeNull();
  expect(screen.queryByLabelText('统计字段')).toBeNull();
  const cursor = screen.getByRole('slider', { name: '查看页数数据点' });
  expect(cursor).toHaveAttribute('aria-valuetext', expect.stringContaining('12:10 · 32 页'));
  fireEvent.change(cursor, { target: { value: '1' } });
  expect(cursor).toHaveAttribute('aria-valuetext', expect.stringContaining('08:10 · 16 页'));
  const mode = screen.getByLabelText('聚合方式');
  fireEvent.change(mode, { target: { value: 'mean' } });
  expect(screen.getByText('24 页')).toBeVisible();
  expect(screen.queryByText(/最低|最高/)).toBeNull();
  expect(screen.queryByRole('slider')).toBeNull();
  fireEvent.change(mode, { target: { value: 'sum' } });
  expect(screen.getByText('48 页')).toBeVisible();
  fireEvent.change(mode, { target: { value: 'points' } });
  expect(screen.getByRole('slider')).toHaveValue('2');
});

it('opens a populated metric, keeps explicit choices and accepts zero as data', async () => {
  const length = { ...pages, field_key: 'length', display_name: '时间', unit: '分钟' };
  mountRecords(async () => ({
    types: [
      { ...reading, id: 'empty', name: '未记录', fields: [pages] },
      { ...reading, fields: [length, pages] },
    ],
    entries: [{ ...note, fields: { pages: 0 } }],
  }));
  await screen.findByText('旧书评');
  fireEvent.click(screen.getByRole('button', { name: '图表' }));
  const type = screen.getByLabelText('统计类型');
  expect(type).toHaveValue('reading');
  const field = screen.getByLabelText('统计字段');
  expect(field).toHaveValue('pages');
  expect(screen.getByText('0 页')).toBeVisible();
  fireEvent.change(field, { target: { value: 'length' } });
  expect(screen.getByText(/没有这个字段的数值/)).toBeVisible();
  fireEvent.change(type, { target: { value: 'empty' } });
  expect(type).toHaveValue('empty');
  expect(screen.queryByLabelText('统计字段')).toBeNull();
  expect(screen.getByText(/没有这个字段的数值/)).toBeVisible();
  fireEvent.change(type, { target: { value: 'reading' } });
  expect(screen.getByText('0 页')).toBeVisible();
});

it('offers the same route out of an empty chart search as the feed and table', async () => {
  mountRecords(async () => ({
    types: [{ ...reading, fields: [pages] }],
    entries: [{ ...note, fields: { pages: 21 } }],
  }));
  await screen.findByText('旧书评');
  fireEvent.click(screen.getByRole('button', { name: '图表' }));
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: '查无此项' } });
  expect(await screen.findByText('没有匹配的记录')).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: '清除筛选' }));
  expect(screen.getByRole('searchbox')).toHaveValue('');
  expect(screen.getByText('21 页')).toBeVisible();
});

it('starts with seven local calendar days and can reach week 53 while earlier data exists', async () => {
  vi.setSystemTime(new Date(2026, 11, 26, 15, 30));
  const loads: (RecordLoadOptions | undefined)[] = [];
  mountRecords(async (range) => {
    loads.push(range);
    return { types: [], entries: [], hasEarlier: loads.length < 53 };
  });
  const endTime = new Date(2026, 11, 26, 23, 59, 59, 999).toISOString().replace('Z', '999Z');
  for (let week = 1; week <= 52; week++) {
    const button = await screen.findByText('加载更早 7 天');
    expect(loads[week - 1]).toEqual({
      startTime: new Date(2026, 11, 27 - 7 * week).toISOString(), endTime,
    });
    fireEvent.click(button);
  }
  await screen.findByText('还没有记录');
  expect(loads).toHaveLength(53);
  expect(loads[52]).toEqual({ startTime: new Date(2025, 11, 21).toISOString(), endTime });
  expect(screen.queryByText('加载更早 7 天')).toBeNull();
});

it('keeps the search term when appending an earlier week after an empty result', async () => {
  const loads: (RecordLoadOptions | undefined)[] = [];
  mountRecords(async (range) => {
    loads.push(range);
    return { types: [reading], entries: loads.length > 1 ? [note] : [], hasEarlier: true };
  });
  await screen.findByText('加载更早 7 天');
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: '旧书' } });
  fireEvent.click(screen.getByText('加载更早 7 天'));
  expect(await screen.findByText('旧书评')).toBeInTheDocument();
  expect(screen.getByRole('searchbox')).toHaveValue('旧书');
  expect(loads[0]?.endTime).toMatch(/\.999999Z$/);
  const earlier = new Date(loads[0]!.startTime!);
  earlier.setDate(earlier.getDate() - 7);
  expect(loads[1]?.startTime).toBe(earlier.toISOString());
});

it('shows deleted and unresolved types without making them available for creation', async () => {
  mountRecords(async () => ({
    types: [], deletedTypes: [reading],
    entries: [note, { ...note, id: 'pending', type_id: 'pending', content_md: '缺失父项', fields: { a: '值待核对' } }],
  }));
  expect(await screen.findByText('旧书评')).toBeInTheDocument();
  expect(screen.getByText(/阅读.*已删除/)).toBeInTheDocument();
  expect(screen.getByText('缺失父项')).toBeInTheDocument();
  expect(screen.getByText('值待核对')).toBeInTheDocument();
  expect(screen.getByText(/类型暂不可用/)).toBeInTheDocument();
  expect(screen.queryByRole('button', { name: '新建记录' })).toBeNull();
});

it.each([true, false])('does not open an incomplete editor when attachment fetch fails (linked=%s)', async (linked) => {
  let failing = true;
  const list = vi.fn(async ({ ownerId }: { ownerId?: string }) => {
    if (failing && ownerId) throw new Error('offline');
    return [];
  });
  mountRecords(async () => ({ types: [reading], entries: [note] }), list, linked ? note.id : undefined, linked);
  if (!linked) fireEvent.click(await screen.findByRole('button', { name: '打开阅读记录' }));
  await waitFor(() => expect(list).toHaveBeenCalledWith({ ownerType: 'custom_record', ownerId: note.id }));
  const retry = await screen.findByRole('button', { name: /详情附件加载失败/ });
  expect(screen.queryByRole('dialog')).toBeNull();
  failing = false;
  fireEvent.click(retry);
  expect(await screen.findByRole('dialog')).toHaveTextContent('旧书评');
});

it('keeps list media failures retryable and does not claim transcript-only results are empty', async () => {
  let failing = true;
  mountRecords(async () => ({ types: [reading], entries: [note] }), async () => {
    if (failing) throw new Error('offline');
    return [{ owner_id: note.id, transcript_text: '来自录音', media_kind: 'audio', id: 'clip' }];
  });
  const retry = await screen.findByRole('button', { name: '附件加载失败，点击重试' });
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: '来自录音' } });
  expect(screen.queryByText('没有匹配的记录')).toBeNull();
  failing = false;
  fireEvent.click(retry);
  expect(await screen.findByText('旧书评')).toBeInTheDocument();
});

it('only reports a missing entry after a successful lookup and permits a failed lookup to retry', async () => {
  let failed = true;
  mountRecords(async (options) => {
    if (options?.entryId && failed) throw new Error('offline');
    return { types: [reading], entries: options?.entryId ? [] : [note] };
  }, undefined, 'gone');
  const retry = await screen.findByRole('button', { name: '记录详情加载失败，点击重试' });
  expect(screen.queryByText(/记录已删除或不存在/)).toBeNull();
  failed = false;
  fireEvent.click(retry);
  expect(await screen.findByText(/记录已删除或不存在/)).toBeInTheDocument();
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(screen.getByText('旧书评')).toBeInTheDocument();
});

it('keeps imported records visible and counts matching rows in each scope', async () => {
  const imported = { ...reading, source_kind: 'external', id: 'steps', name: '步数' } as const;
  mountRecords(async () => ({
    types: [reading, imported],
    entries: [note, {
      ...note, source_kind: 'external', type_id: imported.id, id: 'walk', content_md: '晚间散步',
    }],
  }));
  expect(await screen.findByText('晚间散步')).toBeInTheDocument();
  expect(screen.getByText('旧书评')).toBeInTheDocument();
  expect(screen.getByText('外部导入 · 只读')).toBeInTheDocument();
  const scope = (name: string) => screen.getByRole('button', { name });
  expect(scope('全部记录')).toHaveTextContent('2');
  fireEvent.click(scope('手动记录'));
  expect(screen.queryByText('晚间散步')).toBeNull();
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: '散步' } });
  expect(scope('手动记录')).toHaveTextContent('0');
  expect(scope('外部导入')).toHaveTextContent('1');
  fireEvent.click(scope('外部导入'));
  expect(screen.getByText('晚间散步')).toBeInTheDocument();
  expect(screen.queryByRole('button', { name: '新建记录' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: '表格' }));
  expect(screen.getByText('晚间散步')).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: /打开步数记录/ }));
  expect(await screen.findByRole('dialog')).toHaveTextContent('晚间散步');
});
