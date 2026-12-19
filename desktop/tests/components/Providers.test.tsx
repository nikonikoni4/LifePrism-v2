import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type ModelSnapshot, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { Providers } from '@renderer/spaces/settings/Providers';
import { ChatPanel } from '@renderer/features/chat';
import { chatAdapter } from '@renderer/platform/chatAdapter';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

afterEach(() => {
  vi.restoreAllMocks();
  request.mockReset();
});

function mount(withChat = false) {
  const store = useBackendStatusStore.getState();
  store.setStatus({ ...store.status, state: 'ready', instanceId: 'test' });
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
      {withChat && <ChatPanel view="side" overlay={false} width={390} onChange={vi.fn()} onEscape={vi.fn()} onResize={vi.fn()} />}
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
  expect(snapshot.config.default_model?.model).toBe('deepseek-flash');
  expect(snapshot.config.classification_model?.model).toBe('deepseek-v4-pro');
  fireEvent.click(screen.getByLabelText('移除服务商'));
  expect(screen.getByText(/请先解除/)).toBeTruthy();
});

it('makes the first saved preset available to an open chat without losing the draft', async () => {
  const history = vi.spyOn(chatAdapter, 'history');
  const send = vi.spyOn(chatAdapter, 'send').mockImplementation(async (cmd) => ({
    run_id: cmd.run_id, seq: 1, created_at: new Date().toISOString(), question: cmd.question,
    reference: null, state: 'completed', answer: '收到', error: '',
  }));
  history.mockResolvedValueOnce({
    instance_id: 'test',
    revision: 0,
    bot_name: '小屿',
    turns: [],
    has_more: false,
    session_generation: 0,
    target: null,
  });
  const snapshot = mount(true);
  const input = screen.getByLabelText('聊天内容');
  const button = screen.getByRole('button', { name: '发送消息' });
  fireEvent.change(input, { target: { value: '继续聊天' } });
  fireEvent.click(await screen.findByText('DeepSeek'));
  fireEvent.click(screen.getByText('添加并配置'));
  expect(button).toBeDisabled();
  history.mockImplementation(async () => {
    const ref = snapshot.config.default_model;
    return {
      instance_id: 'test',
      revision: snapshot.revision,
      bot_name: '小屿',
      turns: [],
      has_more: false,
      session_generation: 0,
      target: ref && { name: 'DeepSeek', model: ref.model, address: 'https://api.deepseek.com' },
    };
  });
  fireEvent.click(screen.getByText('保存更改'));
  await screen.findByText('已保存');
  expect(snapshot.config.default_model?.model).toBe('deepseek-flash');
  expect(snapshot.config.classification_model).toBeNull();
  await screen.findByText('DeepSeek · deepseek-flash', { selector: '#chat-hint' });
  expect(input).toHaveValue('继续聊天');
  expect(button).toBeEnabled();
  fireEvent.click(button);
  expect(send).toHaveBeenCalledWith(expect.objectContaining({ question: '继续聊天', revision: 1 }), expect.anything());
  await screen.findByRole('log');
});

it('keeps tuning hidden and uses the official protocol addresses without overwriting a custom URL', async () => {
  mount();
  fireEvent.click(await screen.findByText('DeepSeek'));
  fireEvent.click(screen.getByText('添加并配置'));
  expect(screen.getByText('基础设置')).toBeVisible();
  const advanced = screen.getByText('高级设置').closest('details')!;
  expect(advanced.open).toBe(false);
  expect(advanced).toContainElement(screen.getByLabelText(/最大输出 Token/));
  expect(advanced).toContainElement(screen.getByLabelText(/温度/));
  fireEvent.click(screen.getByText('高级设置'));
  const protocol = screen.getByLabelText(/接入方式/);
  const address = screen.getByLabelText('接口地址');
  expect(address).toHaveValue('https://api.deepseek.com');
  fireEvent.change(protocol, { target: { value: 'anthropic' } });
  expect(address).toHaveValue('https://api.deepseek.com/anthropic');
  fireEvent.change(protocol, { target: { value: 'openai' } });
  expect(address).toHaveValue('https://api.deepseek.com');
  fireEvent.change(address, { target: { value: 'https://example.org/my-proxy' } });
  fireEvent.change(protocol, { target: { value: 'anthropic' } });
  expect(address).toHaveValue('https://example.org/my-proxy');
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
