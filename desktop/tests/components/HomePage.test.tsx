import { WidgetRegistry } from '@renderer/shared/widgets';
import { appCatalog } from '@renderer/app/catalog';
import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Widget, HomeCommand } from '@bridge/home';
import type { DesktopBridgeApi, MediaAttachmentDto, RecordTypeDto, RecordEntryDto } from '@bridge/types';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import HomePage from '@renderer/spaces/home/HomePage';
import { RecordCard } from '@renderer/features/records/home/RecordCard';

const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  delete window.lifeprism;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const type: RecordTypeDto = {
  id: 'walk',
  name: '散步',
  source_kind: 'manual',
  archived: false,
  fields: [
    { field_key: 'km', kind: 'float', display_name: '距离', unit: '公里', highlight: true, active: true },
    { field_key: 'where', kind: 'text', display_name: '地点', unit: '', highlight: false, active: true },
  ],
  description: '',
  icon: 'Leaf',
  color: '#000000',
  sort_order: 0,
  sync_seq: 1,
};
const entry = (day: number): RecordEntryDto => ({
  id: 'r' + day,
  type_id: type.id,
  source_kind: 'manual',
  content_md: '# 第' + day + '次散步\n湖边',
  fields: { km: day - 1, where: '水库' },
  occurred_at: new Date(2026, 11, day).toISOString(),
  sync_seq: 1,
  value_snapshot: '',
});

function show(
  widgets: Widget[],
  opts?: {
    types?: RecordTypeDto[];
    entries?: RecordEntryDto[];
    media?: MediaAttachmentDto[];
    recordsError?: boolean;
    recordsLoad?: ReturnType<typeof vi.fn>;
    mediaList?: ReturnType<typeof vi.fn>;
  },
) {
  const home = vi.fn(async (cmd: HomeCommand) =>
    cmd.action === 'load' ? { version: 1, widgets } : cmd.layout,
  );
  const pushTarget = vi.fn();
  window.lifeprism = {
    home,
    records: {
      load: opts?.recordsLoad ?? vi.fn(async () => {
        if (opts?.recordsError) throw new Error('offline');
        return { types: opts?.types ?? [type], entries: opts?.entries ?? [] };
      }),
    },
    media: { list: opts?.mediaList ?? vi.fn(async () => opts?.media ?? []) },
  } as unknown as DesktopBridgeApi;
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready', instanceId: 'test' } });
  const queryClient = createAppQueryClient();
  if (opts?.recordsError) {
    queryClient.setDefaultOptions({ queries: { retry: false } });
  }
  render(
    <QueryClientProvider client={queryClient}>
      <WidgetRegistry.Provider value={appCatalog.widgets}>
        <HomePage
          params={{}}
          nav={{
            visitId: 'test',
            canGoBack: false,
            backLabel: null,
            pushTarget,
            replaceTarget: vi.fn(),
            selectSpace: vi.fn(),
            goBack: vi.fn(),
          }}
        />
      </WidgetRegistry.Provider>
    </QueryClientProvider>,
  );
  return { home, pushTarget };
}
const config = { mode: 'recent', typeId: type.id, days: 7, highlights: ['km'] } as const;
const widget: Widget = {
  id: 'first',
  kind: 'record',
  size: 's',
  config: { ...config, highlights: ['km'] },
};
const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }));

describe('home layout editor', () => {
  it.each([7, 30, 90] as const)('loads only the configured %i days and their media owners', async (days) => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(new Date(2027, 0, 4, 12));
    const entries = [entry(35 - days), entry(36 - days), entry(35), entry(36), { ...entry(34), type_id: 'other' }];
    const recordsLoad = vi.fn(async () => ({ types: [type], entries }));
    const mediaList = vi.fn(async () => []);
    show(
      [{ id: 'photos', kind: 'record', size: 's', config: { ...config, mode: 'photos', days, highlights: ['km'] } }],
      { recordsLoad, mediaList },
    );
    await screen.findByRole('button', { name: '打开散步' });
    await vi.waitFor(() => expect(mediaList).toHaveBeenCalled());
    expect(recordsLoad).toHaveBeenCalledWith({
      startTime: new Date(2027, 0, 5 - days).toISOString(),
      endTime: new Date(2027, 0, 4, 23, 59, 59, 999).toISOString().replace('Z', '999Z'),
    });
    expect(mediaList).toHaveBeenCalledWith({
      ownerType: 'custom_record',
      ownerIds: ['r35', 'r' + (36 - days)],
    });
  });

  it('does not request media for a trend card', async () => {
    const recordsLoad = vi.fn(async () => ({ types: [type], entries: [entry(1)] }));
    const mediaList = vi.fn(async () => []);
    show(
      [{ id: 'trend', kind: 'record', size: 's', config: { ...config, mode: 'trend', field: 'km', highlights: ['km'] } }],
      { recordsLoad, mediaList },
    );
    await screen.findByRole('button', { name: '打开散步' });
    await vi.waitFor(() => expect(recordsLoad).toHaveBeenCalled());
    expect(mediaList).not.toHaveBeenCalled();
  });

  it('routes by bound type, supports undo, drops cancelled edits, and keeps unsaved changes after failed writes', async () => {
    const { home, pushTarget } = show([widget]);
    fireEvent.click(await screen.findByRole('button', { name: '打开散步' }));
    expect(pushTarget).toHaveBeenCalledWith({ targetId: 'records.home', params: { typeId: type.id } });
    click('编辑首页');
    click('移除散步');
    click('撤销移除');
    click('散步切换至宽卡');
    expect(screen.getByText('最近记录')).toBeVisible();
    click('取消');
    expect(screen.queryByText('最近记录')).toBeNull();
    expect(home).toHaveBeenCalledTimes(1);
    click('编辑首页');
    click('散步切换至宽卡');
    home.mockRejectedValueOnce(new Error('busy'));
    click('完成');
    expect(await screen.findByRole('alert')).toHaveTextContent('更改已保留');
    click('完成');
    await screen.findByRole('button', { name: '编辑首页' });
    expect(home).toHaveBeenLastCalledWith({
      action: 'save',
      instanceId: 'test',
      layout: { version: 1, widgets: [{ ...widget, size: 'm' }] },
    });
  });
  it('preserves a deliberately empty layout', async () => {
    const { home } = show([widget]);
    await screen.findByRole('button', { name: '打开散步' });
    click('编辑首页');
    click('移除散步');
    click('完成');
    await screen.findByRole('button', { name: '编辑首页' });
    expect(home).toHaveBeenLastCalledWith({
      action: 'save',
      instanceId: 'test',
      layout: { version: 1, widgets: [] },
    });
    expect(screen.getByText('首页还没有小组件')).toBeVisible();
  });
  it('keeps separate modes for two widgets bound to the same type', async () => {
    const { home } = show([widget]);
    HTMLDialogElement.prototype.showModal = vi.fn(function (this: HTMLDialogElement) {
      this.open = true;
    });
    HTMLDialogElement.prototype.close = vi.fn();
    await screen.findByRole('button', { name: '打开散步' });
    click('编辑首页');
    click('添加组件');
    click('添加自定义记录');
    const dialog = within(screen.getByRole('dialog'));
    fireEvent.change(dialog.getByLabelText('记录类型'), { target: { value: 'walk' } });
    click('数值趋势');
    expect(dialog.getByRole('button', { name: '应用' })).toBeDisabled();
    const select = dialog.getByLabelText('趋势数值字段');
    expect(within(select).queryByText('地点')).toBeNull();
    fireEvent.change(select, { target: { value: 'km' } });
    click('近 90 天');
    click('应用');
    click('完成');
    await screen.findByRole('button', { name: '编辑首页' });
    expect(home).toHaveBeenLastCalledWith({
      action: 'save',
      instanceId: 'test',
      layout: {
        version: 1,
        widgets: [
          widget,
          expect.objectContaining({
            config: { typeId: 'walk', mode: 'trend', days: 90, field: 'km', highlights: ['km'] },
          }),
        ],
      },
    });
  });
  it('hides and prunes widgets whose custom record type was deleted while keeping healthy ones', async () => {
    const deletedWidget: Widget = {
      id: 'gone',
      kind: 'record',
      size: 's',
      config: { typeId: 'deleted-type', mode: 'recent', days: 30, highlights: [] },
    };
    const { home } = show([deletedWidget, widget]);
    await screen.findByRole('button', { name: '打开散步' });
    await vi.waitFor(() => {
      expect(home).toHaveBeenCalledWith({
        action: 'save',
        instanceId: 'test',
        layout: { version: 1, widgets: [widget] },
      });
    });
    expect(screen.queryByText('记录类型已不可用')).toBeNull();
  });

  it('does not prune widgets when loading records fails transiently', async () => {
    const { home } = show([widget], { recordsError: true });
    await screen.findByRole('button', { name: '重新加载' });
    expect(home).toHaveBeenCalledTimes(1);
  });

  it('renders Scheme A pure-photo cover, mixed-photo thumbnail, and archived badge on home canvas', async () => {
    const snapType: RecordTypeDto = {
      ...type,
      id: 'snap',
      name: '随手拍',
      icon: 'Camera',
      color: '#39776a',
      fields: [],
    };
    const archivedType: RecordTypeDto = {
      ...type,
      id: 'coffee',
      name: '咖啡手记',
      icon: 'Coffee',
      color: '#a16b44',
      archived: true,
    };
    const snapEntry: RecordEntryDto = {
      id: 's1',
      type_id: 'snap',
      source_kind: 'manual',
      content_md: '',
      fields: {},
      occurred_at: new Date().toISOString(),
      sync_seq: 1,
      value_snapshot: '',
    };
    const coffeeEntry: RecordEntryDto = {
      id: 'c1',
      type_id: 'coffee',
      source_kind: 'manual',
      content_md: '耶加雪菲手冲\n花香很明显',
      fields: { km: 4.8 },
      occurred_at: new Date().toISOString(),
      sync_seq: 1,
      value_snapshot: '',
    };
    const photo = (id: string, owner_id: string, sort_order: number) =>
      ({
        id,
        owner_type: 'custom_record',
        owner_id,
        media_kind: 'image',
        sort_order,
      }) as MediaAttachmentDto;
    show(
      [
        { id: 'w-snap', kind: 'record', size: 's', config: { typeId: 'snap', mode: 'photos', days: 30, highlights: [] } },
        { id: 'w-coffee', kind: 'record', size: 's', config: { typeId: 'coffee', mode: 'recent', days: 30, highlights: ['km'] } },
      ],
      {
        types: [snapType, archivedType],
        entries: [snapEntry, coffeeEntry],
        media: [photo('p1', 's1', 0), photo('p2', 's1', 1), photo('p3', 'c1', 0), photo('p4', 'c1', 1)],
      },
    );
    const snapCard = (await screen.findByRole('button', { name: '打开随手拍' })).closest('section')!;
    await vi.waitFor(() => {
      expect(snapCard).toHaveAttribute('data-cover', 'true');
    });
    expect(within(snapCard).queryByText('无正文记录')).toBeNull();
    expect(within(snapCard).getByLabelText('2 张照片')).toBeVisible();

    const coffeeCard = screen.getByRole('button', { name: '打开咖啡手记' }).closest('section')!;
    expect(within(coffeeCard).getByText('已归档')).toBeVisible();
    expect(within(coffeeCard).getByAltText('咖啡手记配图')).toBeVisible();
    expect(within(coffeeCard).getByText('+1')).toBeVisible();
  });
});

it('shows three recent summaries, trend values, archived read-only entries, and inactive trend prompts', () => {
  const props = {
    entries: [entry(1), entry(4), entry(2), entry(3)],
    today: '2026-12-04',
    wide: true,
    configure: vi.fn(),
    type,
    config: { ...config, highlights: ['km'] },
  };
  const { rerender } = render(<RecordCard {...props} />);
  expect(screen.queryByText('第1次散步')).toBeNull();
  expect(screen.getByText('第2次散步')).toBeVisible();
  rerender(<RecordCard {...props} config={{ ...props.config, mode: 'trend', field: 'km' }} />);
  expect(screen.getByText('3 公里')).toBeVisible();
  expect(screen.getByLabelText('近期趋势')).toBeInTheDocument();
  rerender(<RecordCard {...props} type={{ ...type, archived: true }} />);
  expect(screen.getAllByText('第4次散步')[0]).toBeVisible();
  rerender(<RecordCard {...props} type={{ ...type, fields: [] }} />);
  expect(screen.getAllByText('第4次散步')[0]).toBeVisible();
  rerender(
    <RecordCard
      {...props}
      type={{ ...type, fields: [] }}
      config={{ ...props.config, mode: 'trend', field: 'km' }}
    />,
  );
  expect(screen.getByText('趋势字段已停用')).toBeVisible();
});
