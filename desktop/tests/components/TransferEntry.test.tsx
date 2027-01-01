import { QueryClientProvider } from '@tanstack/react-query';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import { ChatFrame } from '@renderer/app/ChatFrame';
import { createAppQueryClient } from '@renderer/app/queryClient';
import type { TransferPort } from '@renderer/features/transfer';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { useShellOptions } from '@renderer/platform/useShellOptions';
import { SettingsPage } from '@renderer/spaces/settings/SettingsPage';

const request = vi.hoisted(() => vi.fn());
const originalStatus = useBackendStatusStore.getState().status;
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));
vi.mock('@renderer/spaces/settings/Providers', () => ({ Providers: () => null }));

const saved = {
  transfer: false, developer: false, tray: true, sync: false, mirror: true,
  canAutostart: false, autostart: false,
};
const nav = {
  visitId: 'settings', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
  replaceTarget: vi.fn(), goBack: vi.fn(), selectSpace: vi.fn(),
};
const entry = () => screen.queryByRole('button', { name: '打开文件传输助手' });
const toggle = () => screen.findByRole('switch', { name: '启用文件传输' });
const dialog = () => screen.queryByRole('dialog', { name: '文件传输助手' });

function Window({ port }: { port?: TransferPort }) {
  const shell = useShellOptions();
  return <ChatFrame chatInstance={0} entries={[]} activeSpace="settings" onSelectSpace={vi.fn()}
    transferEnabled={!shell.error && shell.data?.transfer === true} transferPort={port}>
    <SettingsPage params={{}} nav={nav} />
  </ChatFrame>;
}

function mount(port?: TransferPort) {
  const client = createAppQueryClient();
  render(<QueryClientProvider client={client}><Window port={port} /></QueryClientProvider>);
  fireEvent.click(screen.getByText('通用'));
  return client;
}

beforeEach(() => {
  saved.transfer = false;
  request.mockImplementation(async (raw: SettingsCommand) => {
    const command = settingsCommand.parse(raw);
    if (command.kind === 'personalTransfer' && command.data.op === 'list') throw new Error('请先配对一台手机。');
    if (command.kind === 'setShell' && command.key === 'transfer') saved.transfer = command.enabled;
    else if (command.kind !== 'shell') throw new Error('unexpected request');
    return { ...saved };
  });
  Object.assign(HTMLDialogElement.prototype, {
    showModal(this: HTMLDialogElement) { this.open = true; },
    close(this: HTMLDialogElement) {
      this.open = false;
      this.dispatchEvent(new Event('close'));
    },
  });
});

afterEach(() => {
  cleanup();
  useBackendStatusStore.getState().setStatus(originalStatus);
  vi.useRealTimers();
  request.mockReset();
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'showModal');
  Reflect.deleteProperty(HTMLDialogElement.prototype, 'close');
});

it('only exposes the floating entry after a successful opt-in and shows no fake transfers', async () => {
  mount();
  const button = await toggle();
  expect(button).toHaveAttribute('aria-checked', 'false');
  expect(entry()).toBeNull();
  expect(screen.getByLabelText('打开聊天侧栏')).toBeVisible();
  request.mockRejectedValueOnce(new Error('设置未保存'));
  fireEvent.click(button);
  expect(await screen.findByRole('alert')).toHaveTextContent('设置未保存');
  expect(entry()).toBeNull();
  fireEvent.click(button);
  await waitFor(() => expect(entry()).toBeVisible());
  expect(button).toHaveAttribute('aria-checked', 'true');
  expect(within(screen.getByTestId('module-dock')).queryByLabelText(/传输/)).toBeNull();
  fireEvent.click(entry()!);
  const panel = within(dialog()!);
  expect(await panel.findByText(/请先配对一台手机/)).toBeVisible();
  expect(panel.getByRole('button', { name: '添加文件' })).toBeDisabled();
  expect(panel.getByRole('button', { name: '发送' })).toBeDisabled();
  expect(panel.queryByRole('article')).toBeNull();
  fireEvent.keyDown(window, { ctrlKey: true, key: 'j' });
  expect(screen.getByLabelText('聊天内容')).not.toBeVisible();
  const behind = vi.fn();
  window.addEventListener('keydown', behind);
  try {
    fireEvent.keyDown(panel.getByLabelText('关闭文件传输助手'), { key: 'ArrowLeft' });
    fireEvent.keyDown(panel.getByLabelText('关闭文件传输助手'), { key: 'Escape' });
    expect(behind).not.toHaveBeenCalled();
  } finally {
    window.removeEventListener('keydown', behind);
  }
  fireEvent.click(panel.getByLabelText('关闭文件传输助手'));
  expect(dialog()).toBeNull();
  fireEvent.click(button);
  await waitFor(() => expect(entry()).toBeNull());
  expect(screen.getByLabelText('打开聊天侧栏')).toBeVisible();
});

it('never polls before opening, stops on disable and reopens the original history only on demand', async () => {
  const now = Math.floor(Date.now() / 1000);
  const list = vi.fn(async () => [{
    id: 'sample', kind: 'text' as const, text: '保留的合成记录', status: 'delivered' as const,
    name: '', size: 21, mine: false, createdAt: now, expiresAt: now + 604800,
  }]);
  const client = mount({ list, sync: vi.fn(), send: vi.fn(), retry: vi.fn(), read: vi.fn() });
  const button = await toggle();
  expect(list).not.toHaveBeenCalled();
  fireEvent.click(button);
  await waitFor(() => expect(entry()).toBeVisible());
  expect(list).not.toHaveBeenCalled();
  vi.useFakeTimers();
  await act(async () => { fireEvent.click(entry()!); });
  expect(screen.getByText('保留的合成记录')).toBeVisible();
  expect(list).toHaveBeenCalledTimes(1);
  act(() => useBackendStatusStore.getState().setStatus({ ...originalStatus, connectionGen: 99 }));
  expect(dialog()).toBeVisible();
  saved.transfer = false;
  await act(() => client.invalidateQueries({ queryKey: ['settings', 'shell'] }));
  await act(() => vi.advanceTimersByTimeAsync(10));
  expect(dialog()).toBeNull();
  expect(entry()).toBeNull();
  await act(() => vi.advanceTimersByTimeAsync(9000));
  vi.useRealTimers();
  expect(list).toHaveBeenCalledTimes(1);
  fireEvent.click(button);
  await waitFor(() => expect(entry()).toBeVisible());
  expect(dialog()).toBeNull();
  fireEvent.click(entry()!);
  expect(await screen.findByText('保留的合成记录')).toBeVisible();
  expect(list).toHaveBeenCalledTimes(2);
});
