import { QueryClientProvider } from '@tanstack/react-query';
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { ClassificationMonitor } from '@renderer/spaces/settings/ClassificationMonitor';
import { useClassification } from '@renderer/features/activity/ClassificationAction';
import { isoToLocalDateKey } from '@renderer/shared/time';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));
const initial = useBackendStatusStore.getState().status;
const nav = {
  visitId: 'test',
  canGoBack: false,
  backLabel: null,
  pushTarget: vi.fn(),
  replaceTarget: vi.fn(),
  goBack: vi.fn(),
  selectSpace: vi.fn(),
};
const id = '0195ee63-96ae-745b-8138-de9b70c7eec7';
const started = '2026-12-19T19:52:00.000000Z';
const state = {
  config: { enabled: true, interval_minutes: 5 },
  trace_enabled: false,
  last_run: null,
  running: false,
  pending: 2,
  retrying: 1,
  failed: 0,
  classified: 0,
};
afterEach(() => {
  cleanup();
  request.mockReset();
  nav.pushTarget.mockReset();
  useBackendStatusStore.setState({ status: initial });
});

function display(ui: React.ReactNode) {
  useBackendStatusStore.setState({ status: { ...initial, state: 'ready' } });
  const client = createAppQueryClient();
  render(<QueryClientProvider client={client}>{ui}</QueryClientProvider>);
  return client;
}

function Action() {
  const { action, notice } = useClassification(nav);
  return (
    <>
      {action}
      {notice}
    </>
  );
}

it('requests a single manual classification and invalidates activity data only on completion', async () => {
  request.mockImplementation(async (cmd: SettingsCommand) => {
    if (cmd.kind === 'shell') return { developer: true };
    if (cmd.kind === 'retryClassification') return { ...state, running: true };
    return state;
  });
  const client = display(<Action />);
  const invalidate = vi.spyOn(client, 'invalidateQueries');
  const button = screen.getByText('立即分类');
  await waitFor(() => expect(button).toBeEnabled());
  fireEvent.click(button);
  expect(await screen.findByText('分类中…')).toBeDisabled();
  expect(request).toHaveBeenCalledWith({ kind: 'retryClassification' });
  expect(invalidate).not.toHaveBeenCalled();
  act(() => {
    client.setQueriesData(
      { queryKey: ['settings', 'classification'] },
      { ...state, last_run: id, last_result: '已写入 2 条' },
    );
  });
  expect(await screen.findByText('已写入 2 条')).toBeVisible();
  expect(invalidate).toHaveBeenCalledWith({ queryKey: ['activity'] });
  fireEvent.click(screen.getByText('查看详情'));
  expect(nav.pushTarget).toHaveBeenCalledWith({
    targetId: 'settings.home',
    params: { classificationRun: id },
  });
});

it('does not bypass disabled model consent', async () => {
  request.mockResolvedValue({ ...state, config: { enabled: false } });
  display(<Action />);
  const button = screen.getByText('立即分类');
  await waitFor(() => expect(button).toBeEnabled());
  fireEvent.click(button);
  expect(screen.getByText('前往设置')).toBeInTheDocument();
  expect(request).not.toHaveBeenCalledWith({ kind: 'retryClassification' });
});

it('opens the failing request, includes location and links to the exact local activity', async () => {
  const run = {
    id,
    started_at: started,
    status: 'failed',
    trigger: 'auto',
    classified: 0,
    failed: 1,
    cached: 0,
    total: 1,
    requests: 1,
    duration_ms: 81,
    error: '短时多用途分类错误',
  };
  request.mockImplementation(async (input: SettingsCommand) => {
    const cmd = settingsCommand.parse(input);
    if (cmd.kind === 'classificationMonitor') return { ...run, runs: [run], count: 1, abstained: 0 };
    if (cmd.kind === 'classificationDetail')
      return {
        run,
        items: [
          {
            activity_id: 'one',
            started_at: started,
            app: 'Chrome',
            outcome: 'failed',
            error: 'INVALID_JSON',
          },
        ],
        calls: [
          {
            activity_ids: ['one'],
            stage: 'short',
            duration_ms: 81,
            metrics: { status: 200, model: 'test', attempts: 1 },
            error: 'INVALID_JSON',
            location: '第 2 行第 4 列',
          },
        ],
        reasons: { INVALID_JSON: '解析失败' },
        stages: { short: '标题分类' },
      };
    return state;
  });
  display(<ClassificationMonitor nav={nav} />);
  fireEvent.click(await screen.findByText('失败', { selector: 'span.dev-state' }));
  fireEvent.click(await screen.findByText('查看错误'));
  expect(screen.getByText(/INVALID_JSON.*第 2 行第 4 列/)).toBeVisible();
  expect(screen.getByText(/HTTP 200/)).toBeVisible();
  fireEvent.click(screen.getByTitle('在数据审核中查看'));
  expect(nav.pushTarget).toHaveBeenCalledWith({
    targetId: 'activity.home',
    params: { initialPage: 'review', review: { id: 'one', day: isoToLocalDateKey(started) } },
  });
});

it('rejects non-UUID trace paths and non-date trace selectors', () => {
  for (const bad of [
    { id: '../foo', started },
    { id, started: '../../../../abc' },
  ]) {
    expect(settingsCommand.safeParse({ kind: 'revealClassificationTrace', ...bad }).success).toBe(false);
  }
});
