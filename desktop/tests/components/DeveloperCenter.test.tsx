import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type MonitorPage, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { SettingsPage } from '@renderer/spaces/settings/SettingsPage';
import { DeveloperCenter } from '@renderer/spaces/settings/DeveloperCenter';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));
vi.mock('@renderer/spaces/settings/Providers', () => ({ Providers: () => null }));
afterEach(() => request.mockReset());

const totals = {
  total: 0,
  completed: 0,
  failed: 0,
  cancelled: 0,
  interrupted: 0,
  running: 0,
  average_ms: null,
  input_tokens: null,
  output_tokens: null,
  requests: 0,
  reported: 0,
};

it('developer mode controls visibility only, and evaluation has no actions or requests', async () => {
  const store = useBackendStatusStore.getState();
  store.setStatus({ ...store.status, state: 'ready', instanceId: 'test' });
  let developer = false;
  let queries = 0;
  request.mockImplementation(async (input: SettingsCommand) => {
    const cmd = settingsCommand.parse(input);
    if (cmd.kind === 'setShell' && cmd.key === 'developer') developer = cmd.enabled;
    if (cmd.kind === 'monitor') {
      queries++;
      return { totals, models: [], tools: [], by_tool: [], runs: [] };
    }
    return {
      developer,
      tray: true,
      autostart: false,
      sync: false,
      mirror: true,
      canAutostart: false,
    };
  });
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <SettingsPage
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
  fireEvent.click(screen.getByRole('button', { name: '通用' }));
  const toggle = await screen.findByRole('switch', { name: '开发者模式' });
  expect(screen.queryByText('开发者中心')).toBeNull();
  fireEvent.click(toggle);
  fireEvent.click(await screen.findByText('开发者中心'));
  await screen.findByText('暂无执行记录');
  fireEvent.click(screen.getByText('Agent 评测'));
  expect(screen.getByText('Agent 评测尚未开放')).toBeInTheDocument();
  expect(queries).toBe(1);
  fireEvent.click(screen.getByRole('button', { name: '通用' }));
  fireEvent.click(screen.getByRole('switch', { name: '开发者模式' }));
  await waitFor(() => expect(screen.queryByText('开发者中心')).toBeNull());
});

it('distinguishes a failed follow-up request from a tool error and handles older runs', async () => {
  const run = {
    number: 1,
    attempt: 1,
    state: 'failed',
    started_at: '2026-12-10T09:38:00.000000Z',
    model: 'demo',
    duration_ms: 3000,
    requests: 2,
    reported: 1,
    input_tokens: 10,
    output_tokens: 2,
    failure: 'followup.http_429',
    calls: [{ name: 'agent_read_file', outcome: 'success', duration_ms: 8, failure: null }],
  } as const;
  request.mockResolvedValue({
    totals: { ...totals, total: 2, failed: 2 },
    models: [],
    tools: [],
    by_tool: [],
    runs: [
      run,
      {
        ...run,
        number: 2,
        requests: 1,
        failure: 'agent',
        calls: [
          { name: 'agent_list_files', outcome: 'success', duration_ms: 10, failure: null },
          ...run.calls,
        ],
      },
    ],
  });
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <DeveloperCenter />
    </QueryClientProvider>,
  );
  for (const status of await screen.findAllByText('失败')) fireEvent.click(status);
  expect(screen.getByText('工具调用后请求模型')).toBeVisible();
  expect(screen.getByText(/限流.*HTTP 429/)).toBeVisible();
  expect(screen.getByText(/稍后重试/)).toBeVisible();
  expect(screen.getByText(/此记录未保存具体原因/)).toBeVisible();
  expect(screen.getByText(/2 次工具调用均成功，未记录后续模型请求/)).toBeVisible();
});

it('shows measured outcomes, excludes denied calls and uses local calendar filters', async () => {
  const page: MonitorPage = {
    totals: {
      ...totals,
      total: 1,
      completed: 1,
      requests: 2,
      reported: 1,
      input_tokens: 123,
      output_tokens: 20,
    },
    models: ['demo'],
    tools: ['agent_read_file'],
    by_tool: [
      {
        name: 'agent_read_file',
        success: 1,
        failed: 1,
        denied: 1,
        interrupted: 0,
        cancelled: 0,
        running: 0,
        average_ms: 17,
      },
    ],
    runs: [
      {
        number: 2,
        attempt: 1,
        state: 'completed',
        trace_id: '14e96c11-ae3e-4ac0-9107-c11eaf3dd7a2',
        trace_turn: 3,
        started_at: '2026-11-12T09:38:00.000000Z',
        model: 'demo',
        duration_ms: 3000,
        requests: 2,
        reported: 1,
        input_tokens: 123,
        output_tokens: 20,
        failure: null,
        calls: [
          { name: 'agent_read_file', outcome: 'success', duration_ms: 10, failure: null },
          {
            name: 'agent_read_file',
            outcome: 'denied',
            duration_ms: 1,
            failure: 'permission_denied',
          },
          {
            name: 'agent_read_file',
            outcome: 'failed',
            duration_ms: 40,
            failure: 'param_validation',
          },
        ],
      },
    ],
  };
  request.mockResolvedValue(page);
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <DeveloperCenter />
    </QueryClientProvider>,
  );
  expect(await screen.findByText('1 / 2 成功 · 共 3 次')).toBeInTheDocument();
  expect(screen.getAllByText('50%')).toHaveLength(2);
  fireEvent.click(screen.getByText('已完成'));
  expect(screen.getByText('参数校验失败')).toBeVisible();
  expect(screen.getByText(/用量上报不完整/)).toBeVisible();
  const show = await screen.findByRole('button', { name: '查看执行轨迹' });
  expect(request).toHaveBeenCalledTimes(1);
  request.mockResolvedValueOnce({
    events: [{ step: 1, type: 'tool/call', json: 'private-input' }],
    truncated: false,
    imported: false,
  });
  fireEvent.click(show);
  expect(await screen.findByText('步骤 1')).toBeVisible();
  expect(request).toHaveBeenLastCalledWith({
    kind: 'sessionTrace',
    id: '14e96c11-ae3e-4ac0-9107-c11eaf3dd7a2',
    turn: 3,
    action: 'read',
  });
  fireEvent.click(screen.getByText('tool/call'));
  expect(screen.getByText('private-input')).toBeVisible();
  fireEvent.click(screen.getByText('收起执行轨迹'));
  expect(screen.queryByText('private-input')).toBeNull();
  fireEvent.click(screen.getByText('定位会话文件'));
  await waitFor(() =>
    expect(request).toHaveBeenLastCalledWith(
      expect.objectContaining({ kind: 'sessionTrace', action: 'reveal', turn: 3 }),
    ),
  );
  fireEvent.change(screen.getByLabelText('统计时间'), { target: { value: '1' } });
  await screen.findByText('已完成');
  fireEvent.click(screen.getByRole('button', { name: '读取文件' }));
  await waitFor(() =>
    expect(request).toHaveBeenLastCalledWith(
      expect.objectContaining({ data: expect.objectContaining({ tool: 'agent_read_file' }) }),
    ),
  );
  const { start, end } = request.mock.calls.at(-1)![0].data;
  const midnight = new Date();
  midnight.setHours(0, 0, 0, 0);
  expect(start).toBe(midnight.getTime());
  expect(end).toBe(midnight.setDate(midnight.getDate() + 1));
});
