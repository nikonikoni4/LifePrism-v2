import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, RecordChange, RecordEntryDto, RecordTypeDto } from '@bridge/types';
import { createAppQueryClient } from '@renderer/app/queryClient';
import RecordsPage from '@renderer/features/records/RecordsPage';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

vi.mock('@renderer/features/values', () => ({
  valuesApi: { getUniverse: async () => ({ values: [] }) },
}));
vi.mock('@renderer/features/commitments', () => ({
  commitmentsApi: { list: async () => ({ items: [] }) },
}));

const initial = useBackendStatusStore.getState().status;
const running: RecordTypeDto = {
  id: 'run', name: '跑步', source_kind: 'manual', archived: false, description: '晨练',
  icon: 'Footprints', color: '#437765', sort_order: 1, sync_seq: 8,
  fields: [
    { field_key: 'km', display_name: '距离', kind: 'float', unit: 'km', active: true, highlight: true },
    { field_key: 'time', display_name: '用时', kind: 'integer', unit: '分钟', active: true, highlight: false },
  ],
};
const archived = { ...running, id: 'old', name: '旧跑步', archived: true };
const reading = { ...running, id: 'read', name: '阅读', fields: [] };
const imported = { ...running, id: 'steps', name: '导入步数', source_kind: 'external' } as const;

function mount(types: RecordTypeDto[], typeId?: string) {
  const client = createAppQueryClient();
  const entries: RecordEntryDto[] = types.map((t) => ({
    id: 'entry-' + t.id, type_id: t.id, source_kind: t.source_kind, content_md: t.name + '日记',
    occurred_at: new Date().toISOString(), fields: {}, sync_seq: 1, value_snapshot: '',
  }));
  const change = vi.fn(async (input: RecordChange) => {
    if (input.action === 'type') {
      const updated = {
        ...input.data, id: input.id, sync_seq: input.syncSeq + 1, source_kind: 'manual' as const,
      };
      types = types.filter((t) => t.id !== input.id).concat(updated);
    }
  });
  window.lifeprism = {
    records: { load: async () => ({ types, entries }), change },
    media: { list: async () => [] },
  } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'type-test' } });
  render(
    <QueryClientProvider client={client}>
      <RecordsPage params={{ typeId }} nav={{
        visitId: 'types', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
        replaceTarget: vi.fn(), selectSpace: vi.fn(), goBack: vi.fn(),
      }} />
    </QueryClientProvider>,
  );
  return change;
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  delete window.lifeprism;
  useBackendStatusStore.setState({ status: initial });
});

const sidebar = () => within(screen.getByRole('complementary'));
const dialog = () => within(screen.getByRole('dialog'));
const manage = () => fireEvent.click(sidebar().getByRole('button', { name: '管理类型' }));
const click = (name: string | RegExp) => fireEvent.click(dialog().getByRole('button', { name }));

it('hides archived types from the sidebar and new entries but keeps their history', async () => {
  mount([archived, running, imported]);
  expect(await screen.findByText('旧跑步日记')).toBeVisible();
  expect(sidebar().queryByText('旧跑步')).toBeNull();
  expect(sidebar().queryByText('已归档')).toBeNull();
  expect(sidebar().getByText('跑步')).toBeVisible();
  fireEvent.click(sidebar().getByRole('button', { name: '手动记录' }));
  expect(screen.getByText('旧跑步日记')).toBeVisible();
  expect(screen.queryByText('导入步数日记')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: '新建记录' }));
  const select = dialog().getByLabelText('记录类型');
  expect(select).toHaveValue(running.id);
  expect(within(select).getAllByRole('option')).toHaveLength(1);
});

it('archives the selected type into management and returns to all with filters intact', async () => {
  const change = mount([reading, running], running.id);
  await screen.findByText('跑步日记');
  fireEvent.change(screen.getByRole('searchbox'), { target: { value: '日记' } });
  fireEvent.click(screen.getByRole('button', { name: '最近 7 天' }));
  click('最近7天');
  click(/完成/);
  const range = screen.getByRole('button', { name: /\d{4}-\d{2}-\d{2} – / }).textContent;
  manage();
  expect(dialog().getByLabelText('类型名称')).toHaveValue('跑步');
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  click('归档类型');
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(change).toHaveBeenCalledWith(expect.objectContaining({
    id: 'run', syncSeq: 8, action: 'type',
    data: expect.objectContaining({ archived: true, fields: running.fields }),
  }));
  expect(sidebar().queryByText('跑步')).toBeNull();
  expect(screen.getByRole('heading', { name: '全部记录' })).toBeVisible();
  expect(screen.getByRole('searchbox')).toHaveValue('日记');
  expect(screen.getByRole('button', { name: /\d{4}-\d{2}-\d{2} – / })).toHaveTextContent(range!);
  expect(screen.getByText('跑步日记')).toBeVisible();
  expect(screen.getByText('阅读日记')).toBeVisible();
  expect(screen.getByRole('button', { name: '新建记录' })).toBeEnabled();
});

it('opens archived history from the group without restoring it, then restores from that selection', async () => {
  const change = mount([archived, running, imported]);
  await screen.findByText('跑步日记');
  manage();
  expect(dialog().getByLabelText('类型名称')).toHaveValue('跑步');
  expect(dialog().queryByText('导入步数')).toBeNull();
  expect(dialog().getByRole('button', { name: /已归档/ })).toHaveAttribute('aria-expanded', 'false');
  click(/已归档/);
  click('旧跑步');
  click('查看记录');
  expect(change).not.toHaveBeenCalled();
  expect(screen.getByText('旧跑步日记')).toBeVisible();
  expect(screen.queryByText('跑步日记')).toBeNull();
  expect(screen.queryByRole('button', { name: '新建记录' })).toBeNull();
  expect(sidebar().queryByText('旧跑步')).toBeNull();
  manage();
  expect(dialog().getByRole('button', { name: /已归档/ })).toHaveAttribute('aria-expanded', 'true');
  expect(dialog().getByLabelText('类型名称')).toHaveValue('旧跑步');
  click('恢复类型');
  expect(await sidebar().findByText('旧跑步')).toBeVisible();
  expect(change).toHaveBeenCalledWith(expect.objectContaining({
    id: archived.id, syncSeq: archived.sync_seq, action: 'type',
    data: expect.objectContaining({ archived: false, fields: archived.fields }),
  }));
  expect(screen.getByRole('button', { name: '新建记录' })).toBeEnabled();
});

it('keeps recovery and creation reachable when every manual type is archived', async () => {
  mount([archived, imported]);
  await screen.findByText('旧跑步日记');
  expect(screen.queryByRole('button', { name: '新建记录' })).toBeNull();
  manage();
  expect(dialog().getByRole('button', { name: '旧跑步' })).toHaveAttribute('aria-pressed', 'true');
  expect(dialog().getByRole('button', { name: '恢复类型' })).toBeEnabled();
  click('新建类型');
  expect(dialog().getByLabelText('类型名称')).toHaveValue('');
  expect(dialog().queryByRole('button', { name: /归档类型|恢复类型|更多/ })).toBeNull();
});

it('keeps unsaved changes when a switch, history jump or close is cancelled', async () => {
  const change = mount([archived, reading], archived.id);
  await screen.findByText('旧跑步日记');
  manage();
  const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
  fireEvent.change(dialog().getByLabelText('类型名称'), { target: { value: '冬天跑步' } });
  click('旧跑步');
  expect(confirm).not.toHaveBeenCalled();
  for (const target of ['阅读', '新建类型', '查看记录', '取消']) {
    click(target);
    expect(confirm).toHaveBeenLastCalledWith('放弃未保存的类型修改？');
    expect(dialog().getByLabelText('类型名称')).toHaveValue('冬天跑步');
  }
  confirm.mockReturnValue(true);
  click('阅读');
  expect(dialog().getByLabelText('类型名称')).toHaveValue('阅读');
  expect(change).not.toHaveBeenCalled();
});

it('keeps the current scope and draft when archive is cancelled or the write fails', async () => {
  const change = mount([running, reading], running.id);
  change.mockRejectedValueOnce(new Error('类型已更新，请重试'));
  await screen.findByText('跑步日记');
  manage();
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false).mockReturnValue(true);
  fireEvent.change(dialog().getByLabelText('简短说明'), { target: { value: '夜跑' } });
  click('归档类型');
  expect(confirm).toHaveBeenCalledWith(expect.stringContaining('保存修改并归档'));
  expect(change).not.toHaveBeenCalled();
  click('归档类型');
  expect(await dialog().findByRole('alert')).toHaveTextContent('类型已更新，请重试');
  expect(sidebar().getByText('跑步').closest('button')).toHaveAttribute('aria-pressed', 'true');
  expect(dialog().getByLabelText('简短说明')).toHaveValue('夜跑');
  click('保存');
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(change).toHaveBeenLastCalledWith(expect.objectContaining({
    id: running.id, data: expect.objectContaining({ archived: false, description: '夜跑' }),
  }));
});

it('preserves field identities and kinds when reordering, retiring and adding fields', async () => {
  const change = mount([running]);
  await screen.findByText('跑步日记');
  manage();
  const names = () => dialog().getAllByLabelText('字段名称');
  expect(dialog().getAllByLabelText('字段类型').every((el) => el.matches(':disabled'))).toBe(true);
  click('字段操作 · 用时');
  fireEvent.click(within(dialog().getByDisplayValue('用时').closest('tr')!).getByText('上移'));
  expect(names()[0]).toHaveValue('用时');
  click('添加字段');
  fireEvent.change(names()[2]!, { target: { value: '距离补充' } });
  fireEvent.click(dialog().getAllByLabelText('重点')[0]!);
  expect(dialog().getAllByLabelText('重点')[2]).toBeDisabled();
  click('字段操作 · 距离');
  fireEvent.click(within(dialog().getByDisplayValue('距离').closest('tr')!).getByText('停用字段'));
  expect(dialog().getByRole('status')).toHaveTextContent('历史值仍可查看');
  expect(names()[1]).toBeDisabled();
  expect(dialog().getAllByLabelText('重点')[1]).toBeEnabled();
  click('保存');
  await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
  expect(change).toHaveBeenCalledWith(expect.objectContaining({
    id: running.id, syncSeq: running.sync_seq, action: 'type',
    data: expect.objectContaining({
      fields: [
        { ...running.fields[1], highlight: true },
        { ...running.fields[0], active: false, highlight: false },
        { field_key: 'text', display_name: '距离补充', kind: 'text', active: true, highlight: false, unit: '' },
      ],
    }),
  }));
});
