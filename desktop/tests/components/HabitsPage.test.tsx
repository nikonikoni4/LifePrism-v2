import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { habitsCommand, type Snapshot } from '@bridge/habits';
import HabitsPage from '@renderer/features/habits/HabitsPage';
import { requestHabits } from '@renderer/platform/habitsAdapter';

vi.mock('@renderer/features/commitments', () => ({
  commitmentsApi: { list: async () => ({ items: [] }) },
}));
vi.mock('@renderer/features/values', () => ({
  valuesApi: { getUniverse: async () => ({ values: [] }) },
}));
vi.mock('@renderer/platform/habitsAdapter', () => ({ requestHabits: vi.fn() }));

// jsdom lacks scrolling and the native top layer.
if (!HTMLElement.prototype.scrollTo) HTMLElement.prototype.scrollTo = vi.fn();
if (!HTMLDialogElement.prototype.showModal) {
  HTMLDialogElement.prototype.showModal = function () {
    this.open = true;
  };
  HTMLDialogElement.prototype.close = function () {
    this.open = false;
  };
}
const id = '019f2f6a-0000-7000-8000-000000000001';
function fixture(done: boolean, revision = done ? 2 : 1): Snapshot {
  return {
    today: '2026-12-28',
    zone: 'Asia/Shanghai',
    instance_id: 'win#test',
    revision,
    thresholds: [[2, 4, 6, 7, 9, 11, 12]],
    weeks: [2],
    trend: [null, null, null, 0],
    heat: {},
    chains: [{ id: 'c', name: '午间', anchor: '午饭后', reminder: '', steps: [id], revision: 1 }],
    cards: [
      {
        id,
        revision,
        due: true,
        done,
        lifetime: done ? 12 : 11,
        recent: [],
        eligible: [],
        profile: { name: '散步', cue: '', minimum: '先站起来', icon: '散步', motivation: '' },
        plan: {
          level: 0,
          start: '2026-12-15',
          reason: 'create',
          days: [1, 2, 3, 4, 5, 6, 7],
          frequency: 'daily',
        },
        challenge: {
          level: 0,
          start: '2026-12-15',
          end: '2026-12-28',
          count: done ? 12 : 11,
          total: 14,
          goal: 12,
          streak: done ? 12 : 11,
          status: 'active',
        },
      },
    ],
  };
}
function mount() {
  const client = new QueryClient();
  render(
    <QueryClientProvider client={client}>
      <HabitsPage />
    </QueryClientProvider>,
  );
}
describe('Windows habit cards', () => {
  it('keeps the last day reversible and refreshes chain, score and threshold together', async () => {
    const api = vi
      .mocked(requestHabits)
      .mockReset()
      .mockResolvedValueOnce(fixture(false))
      .mockResolvedValueOnce(fixture(true))
      .mockResolvedValueOnce(fixture(false, 3));
    mount();
    const card = within(await screen.findByRole('article', { name: '散步' }));
    expect(screen.getByText('先站起来')).toBeInTheDocument();
    expect(screen.getByText('还剩 1 项')).toBeInTheDocument();
    fireEvent.click(card.getByRole('button', { name: '打卡' }));
    expect(await card.findByText('已达标')).toBeInTheDocument();
    expect(screen.getByText('100%')).toBeInTheDocument();
    expect(screen.getByText('今日全部完成')).toBeInTheDocument();
    expect(screen.queryByText('还剩 1 项')).not.toBeInTheDocument();
    expect(screen.queryByText('先站起来')).toBeNull();
    expect(habitsCommand.safeParse(api.mock.calls[1]?.[0]).success).toBe(true);
    fireEvent.click(card.getByRole('button', { name: '已打卡' }));
    expect(await card.findByText('12 次达标')).toBeInTheDocument();
    expect(screen.getByText('还剩 1 项')).toBeInTheDocument();
    expect(api.mock.calls[2]?.[0]).toMatchObject({
      kind: 'write',
      data: { id, revision: 2, today: '2026-12-28', action: 'undo' },
    });
  });
  it('keeps the request identity on retry after a lost response', async () => {
    const api = vi
      .mocked(requestHabits)
      .mockReset()
      .mockResolvedValue(fixture(false))
      .mockResolvedValueOnce(fixture(false))
      .mockRejectedValueOnce(new Error('断连'));
    mount();
    const button = await screen.findByRole('button', { name: '打卡' });
    fireEvent.click(button);
    await screen.findByRole('alert');
    await waitFor(() => expect(button).toBeEnabled());
    fireEvent.click(button);
    await waitFor(() => expect(api.mock.calls[3]?.[0]).toEqual(api.mock.calls[1]?.[0]));
  });
  it('keeps a stale draft visible and requires review before reapplying it', async () => {
    const api = vi
      .mocked(requestHabits)
      .mockReset()
      .mockResolvedValueOnce(fixture(false))
      .mockRejectedValueOnce(new Error('版本冲突'))
      .mockResolvedValue(fixture(true));
    mount();
    fireEvent.click(await screen.findByRole('button', { name: '习惯管理' }));
    fireEvent.click(await screen.findByRole('button', { name: '编辑' }));
    const field = await screen.findByPlaceholderText('例如，午饭后散步 15 分钟');
    fireEvent.change(field, { target: { value: '走路' } });
    const save = screen.getByRole('button', { name: '保存习惯' });
    fireEvent.click(save);
    const review = await screen.findByRole('button', { name: '已核对，保留草稿继续编辑' });
    expect(field).toHaveValue('走路');
    expect(save).toBeDisabled();
    fireEvent.click(review);
    fireEvent.click(save);
    await waitFor(() =>
      expect(api.mock.calls[3]?.[0]).toMatchObject({
        kind: 'write',
        data: { action: 'save', revision: 2, profile: { name: '走路' } },
      }),
    );
  });
  it('submits only the chosen eligible dates as one operation', async () => {
    const snapshot = fixture(false);
    snapshot.heat = Object.fromEntries(
      Array.from({ length: 84 }, (_, i) => [
        new Date(Date.UTC(2026, 11, 28 - i)).toISOString().slice(0, 10),
        i === 1 ? 1 : 0,
      ]),
    );
    snapshot.cards[0]!.eligible = ['2026-12-26'];
    snapshot.cards[0]!.recent = ['2026-12-27'];
    const api = vi.mocked(requestHabits).mockReset().mockResolvedValue(snapshot);
    mount();
    fireEvent.click(await screen.findByRole('button', { name: '补签' }));
    const dialog = within(await screen.findByRole('dialog'));
    expect(dialog.getByText('今天').closest('button')).toBeDisabled();
    expect(dialog.getByText('已打卡').closest('button')).toBeDisabled();
    fireEvent.click(dialog.getByText('可补'));
    fireEvent.click(dialog.getByRole('button', { name: '补签 1 天' }));
    await waitFor(() =>
      expect(api.mock.calls[1]?.[0]).toMatchObject({
        kind: 'write',
        data: { action: 'backfill', dates: ['2026-12-26'] },
      }),
    );
  });
  it('rejects unknown bridge fields and invalid weekdays', () => {
    const data = {
      today: '2026-12-28',
      zone: 'UTC',
      request_id: id,
      instance_id: 'win#test',
      action: 'save',
    };
    expect(habitsCommand.safeParse({ kind: 'write', data: { ...data, days: [0, 7] } }).success).toBe(
      false,
    );
    expect(habitsCommand.safeParse({ kind: 'list', zone: 'UTC', path: '/other' }).success).toBe(false);
  });
});
