import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type ModelSnapshot, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { Providers } from '@renderer/spaces/settings/Providers';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

afterEach(() => {
  vi.restoreAllMocks();
  request.mockReset();
});

function mount() {
  const store = useBackendStatusStore.getState();
  store.setStatus({ ...store.status, state: 'ready' });
  const snapshot: ModelSnapshot = {
    instance_id: 'test',
    revision: 0,
    secured: [],
    config: { providers: [], default_model: null, classification_model: null },
  };
  request.mockImplementation(async (raw: SettingsCommand) => {
    const cmd = settingsCommand.parse(raw);
    if (cmd.kind === 'probe') return { models: [], elapsed_ms: 9 };
    if (cmd.kind === 'save') {
      snapshot.config = cmd.data.config;
      snapshot.revision++;
      snapshot.secured = cmd.data.credential ? [cmd.data.credential.provider_id] : [];
    }
    return structuredClone(snapshot);
  });
  Object.assign(HTMLDialogElement.prototype, { showModal: vi.fn(), close: vi.fn() });
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <Providers />
    </QueryClientProvider>,
  );
  return snapshot;
}

it('probes only on demand and saves independent assignments without reading back keys', async () => {
  const snapshot = mount();
  fireEvent.click(await screen.findByText('DeepSeek'));
  fireEvent.click(screen.getByText('添加并配置'));
  fireEvent.click(screen.getByText('填写密钥'));
  fireEvent.change(screen.getByLabelText('新密钥'), { target: { value: 'test-only' } });
  for (const [label, index] of [
    ['默认模型', 1],
    ['窗口自动分类', 2],
  ] as const) {
    const select = screen.getByLabelText<HTMLSelectElement>(label);
    fireEvent.change(select, { target: { value: select.options[index]!.value } });
  }
  expect(request).toHaveBeenCalledTimes(1);
  fireEvent.click(screen.getByText('测试连接'));
  await screen.findByText(/连接成功/);
  fireEvent.click(screen.getByText('保存更改'));
  await screen.findByText('已保存');
  expect(screen.queryByLabelText('新密钥')).toBeNull();
  expect(JSON.stringify(snapshot)).not.toContain('test-only');
  expect(snapshot.config.default_model?.model).toBe('deepseek-chat');
  expect(snapshot.config.classification_model?.model).toBe('deepseek-reasoner');
  fireEvent.click(screen.getByLabelText('移除服务商'));
  expect(screen.getByText(/请先解除/)).toBeTruthy();
});

it('discards a newly added provider locally without writing a revision', async () => {
  const snapshot = mount();
  vi.spyOn(window, 'confirm').mockReturnValue(true);
  fireEvent.click(await screen.findByText('Ollama'));
  fireEvent.click(screen.getByText('添加并配置'));
  fireEvent.click(screen.getByLabelText('移除服务商'));
  await screen.findByText('选择第一个服务商');
  expect(snapshot.revision).toBe(0);
});
