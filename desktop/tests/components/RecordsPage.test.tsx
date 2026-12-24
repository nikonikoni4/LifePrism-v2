import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, RecordEntryDto, RecordTypeDto } from '@bridge/types';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import RecordsPage from '@renderer/features/records/RecordsPage';

vi.mock('@renderer/features/media', () => ({
  useOwnerTypeMedia: () => ({ data: [], isPending: false }),
}));
vi.mock('@renderer/features/records/Editors', () => ({
  EntryEditor: ({ item }: { item: { entry: RecordEntryDto } }) => <div role="dialog">{item.entry.content_md}</div>,
}));

const initial = useBackendStatusStore.getState().status;
afterEach(() => {
  cleanup();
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
  client.setQueryData(['records', 'test'], { types: [type], entries: [] });
  window.lifeprism = {
    records: { load: async () => ({ types: [type], entries: [entry] }) },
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
  fireEvent.click(screen.getByRole('button', { name: /全部时间/ }));
  expect(document.querySelectorAll('input[type="date"]')).toHaveLength(0);
  expect(screen.getByRole('dialog', { name: '日期范围' })).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: '最近7天' }));
  expect(screen.getByRole('button', { name: '完成 · 7天' })).toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: '完成 · 7天' }));
  expect(screen.getByText('日期范围')).toBeInTheDocument();
});
