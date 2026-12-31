import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, within, waitFor } from '@testing-library/react';
import { afterEach, describe, it, expect, vi } from 'vitest';
import type { RecordTypeDto } from '@bridge/types';
import { EntryEditor } from '@renderer/features/records/Editors';
import type { Item } from '@renderer/features/records/model';

vi.mock('@renderer/features/values', () => ({
  valuesApi: { getUniverse: async () => ({ values: [] }) },
}));
vi.mock('@renderer/features/commitments', () => ({
  commitmentsApi: { list: async () => ({ items: [] }) },
}));
const type: RecordTypeDto = {
  name: '阅读',
  id: 'read',
  description: '',
  archived: false,
  source_kind: 'manual',
  sort_order: 0,
  icon: 'BookOpen',
  color: '#946842',
  sync_seq: 1,
  fields: [
    {
      field_key: 'notes',
      display_name: '摘录',
      active: true,
      kind: 'text',
      unit: '',
      highlight: false,
    },
    {
      field_key: 'pages',
      display_name: '页数',
      active: true,
      kind: 'integer',
      unit: '页',
      highlight: false,
    },
  ],
};
function setup(item?: Item) {
  const change = vi.fn().mockResolvedValue(undefined);
  const close = vi.fn();
  render(
    <QueryClientProvider client={new QueryClient()}>
      <EntryEditor
        types={[type]}
        initial={item?.type ?? type}
        instance="test"
        change={change}
        close={close}
        item={item}
      />
    </QueryClientProvider>,
  );
  // jsdom does not implement HTMLDialogElement.showModal.
  screen.getByRole('dialog', { hidden: true }).setAttribute('open', '');
  return { change, close };
}
const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }));
afterEach(() => {
  cleanup();
  delete window.lifeprism;
  vi.restoreAllMocks();
});

it.each(['保存记录', '关闭'])('暂存媒体仅由当前编辑器处理 · %s', async (action) => {
  const discard = vi.fn().mockResolvedValue({ deleted: true });
  window.lifeprism = {
    media: {
      pickAndUpload: async () => ({
        ok: true, cancelled: false, failures: [],
        items: ['one', 'two'].map((id, sort_order) => ({ id, sort_order, media_kind: 'image', ext: 'png' })),
      }),
      delete: discard,
    },
  } as unknown as NonNullable<Window['lifeprism']>;
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  const { change, close } = setup();
  click('添加图片、视频或音频');
  await screen.findByText(/附件 2/);
  fireEvent.click(screen.getAllByTitle('移除附件')[0]!);
  click(action);
  await waitFor(() => expect(close).toHaveBeenCalledOnce());
  if (action === '关闭') {
    expect(change).not.toHaveBeenCalled();
    expect(discard.mock.calls.map((args) => [args[0], args[3]])).toEqual([['one', true], ['two', true]]);
  } else {
    expect(discard).not.toHaveBeenCalled();
    expect(change).toHaveBeenCalledWith(expect.any(String), 0,
      expect.objectContaining({ media_order: ['two'], remove: ['one'] }));
  }
});

it.each(['deleted', 'missing'] as const)('protects %s record types while displaying historical fields', async (typeState) => {
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  const { change } = setup({
    type, typeState, media: [],
    entry: {
      id: 'old', content_md: '笔记', occurred_at: '2026-12-16T08:00:00.000000Z',
      fields: { notes: '原始摘录' }, type_id: type.id, sync_seq: 3, value_snapshot: '',
      source_kind: 'manual',
    },
  });
  expect(screen.getByText('原始摘录')).toBeInTheDocument();
  expect(screen.queryByRole('button', { name: '编辑记录' })).toBeNull();
  if (typeState === 'deleted') {
    click('删除记录');
    await waitFor(() => expect(change).toHaveBeenCalledWith('old', 3, {
      action: 'delete', collection: 'entries',
    }));
  } else {
    expect(screen.queryByRole('button', { name: '删除记录' })).toBeNull();
    expect(change).not.toHaveBeenCalled();
  }
});

describe('自定义记录长文本', () => {
  it('收起正文和返回表单保留多行内容，保存记录时才提交', async () => {
    const { change, close } = setup();
    const body = '# 笔记\n\n' + '很长的一段话\n'.repeat(80);
    fireEvent.change(screen.getByLabelText('正文'), { target: { value: body } });
    fireEvent.change(screen.getByLabelText(/页数/), { target: { value: '0' } });
    click('收起正文');
    expect(screen.queryByRole('textbox', { name: '正文' })).toBeNull();
    click('展开编辑摘录');
    const editor = within(screen.getByRole('dialog', { name: '阅读 · 摘录' }));
    fireEvent.change(editor.getByRole('textbox'), { target: { value: '摘录\n**重点**' } });
    click('预览');
    expect(editor.getByText('重点').tagName).toBe('STRONG');
    click('完成编辑');
    expect(screen.getByLabelText('摘录')).toHaveValue('摘录\n**重点**');
    click('显示正文');
    expect(screen.getByLabelText('正文')).toHaveValue(body);
    click('展开编辑正文');
    const dialog = screen.getByRole('dialog', { name: '阅读 · 正文' });
    fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: body + '结尾' } });
    fireEvent(dialog, new Event('cancel', { cancelable: true }));
    expect(close).not.toHaveBeenCalled();
    expect(change).not.toHaveBeenCalled();
    click('收起正文');
    click('保存记录');
    await waitFor(() => expect(close).toHaveBeenCalledOnce());
    expect(change).toHaveBeenCalledWith(
      expect.any(String),
      0,
      expect.objectContaining({
        data: expect.objectContaining({
          content_md: body + '结尾',
          fields: { pages: 0, notes: '摘录\n**重点**' },
        }),
      }),
    );
  });
  it('导入记录在详情中标注来源，不能编辑或删除', () => {
    const { close, change } = setup({
      type: { ...type, source_kind: 'external' },
      media: [],
      entry: {
        id: 'imported',
        content_md: '晚间阅读',
        occurred_at: '2026-12-16T08:00:00.000000Z',
        fields: { pages: 7 },
        type_id: type.id,
        sync_seq: 2,
        value_snapshot: '',
        source_kind: 'external',
      },
    });
    const dialog = screen.getByRole('dialog', { name: '记录详情' });
    expect(within(dialog).getByText('外部导入 · 只读')).toBeVisible();
    expect(within(dialog).queryByRole('button', { name: '编辑记录' })).toBeNull();
    expect(within(dialog).queryByRole('button', { name: '删除记录' })).toBeNull();
    click('返回');
    expect(close).toHaveBeenCalledOnce();
    expect(change).not.toHaveBeenCalled();
  });

  it('详情和停用字段只能展开阅读，不能修改', () => {
    const archived = { ...type, fields: type.fields.map((f) => ({ ...f, active: false })) };
    setup({
      type: archived,
      media: [],
      entry: {
        id: 'one',
        content_md: '正文内容',
        occurred_at: '2026-12-16T08:00:00.000000Z',
        fields: { notes: '**原文**' },
        type_id: type.id,
        sync_seq: 3,
        value_snapshot: '',
        source_kind: 'manual',
      },
    });
    click('展开阅读正文');
    expect(screen.queryByRole('textbox')).toBeNull();
    click('返回记录');
    click('编辑记录');
    click('展开阅读摘录');
    expect(screen.queryByRole('button', { name: '写作' })).toBeNull();
    expect(
      within(screen.getByRole('dialog', { name: '阅读 · 摘录' })).getByText('原文'),
    ).toBeVisible();
  });
});
