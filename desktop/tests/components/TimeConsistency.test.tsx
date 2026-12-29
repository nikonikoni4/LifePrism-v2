import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { act, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, DiaryConflictCopyDto, MoodEntryDto } from '@bridge/types';
import { DiaryConflictDrawer } from '@renderer/features/diary/DiaryConflictDrawer';
import { MoodPage } from '@renderer/features/mood/MoodPage';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { formatLocalDateTime, useFollowTodayDate, useToday } from '@renderer/shared/time';

function TodayProbe({ initial }: { initial?: string }) {
  const today = useToday();
  const [date, setDate] = useFollowTodayDate(initial);
  return (
    <div>
      <span data-testid="probe-today">{today}</span>
      <span data-testid="probe-date">{date}</span>
      <button type="button" onClick={() => setDate('2026-04-20')}>
        pick-old
      </button>
    </div>
  );
}

function createMinimalMoodBridge(existingEntry: MoodEntryDto) {
  const createEntry = vi.fn(async (input) => ({
    id: input.id ?? 'mood-new',
    score: input.score,
    mood_words: input.moodWords ?? [],
    factors: input.factors ?? [],
    content: input.content ?? '',
    occurred_at: input.occurredAt ?? '2026-05-02T00:10:00.000000Z',
    created_at: '2026-05-02T00:10:00.000000Z',
    updated_at: '2026-05-02T00:10:00.000000Z',
    updated_by: 'win#a1b2c3d4e5f6',
    sync_seq: 20,
  }));
  const updateEntry = vi.fn(async (input) => ({
    ...existingEntry,
    score: input.score ?? existingEntry.score,
    content: input.content ?? existingEntry.content,
    occurred_at: input.occurredAt ?? existingEntry.occurred_at,
    sync_seq: existingEntry.sync_seq + 1,
  }));

  const bridge: DesktopBridgeApi = {
    home: vi.fn().mockResolvedValue(null),
    activity: vi.fn(),
    habits: vi.fn(),
    timeBlocks: vi.fn().mockResolvedValue({ items: [], total: 0 }),
    settings: vi.fn(),
    chat: {
      history: vi.fn(),
      send: vi.fn(),
      stop: vi.fn(),
      settings: vi.fn(),
      saveSettings: vi.fn(),
      decision: vi.fn(),
      openAgentDir: vi.fn(),
    },
    backend: {
      getStatus: vi.fn(async () => ({
        state: 'ready' as const,
        connectionGen: 1,
        instanceId: 'win#a1b2c3d4e5f6',
        mirrorEnabled: false,
        syncEnabled: false,
        errorCode: null,
        errorDetail: null,
      })),
      getHealth: vi.fn(),
      restart: vi.fn(),
      onStatusChanged: vi.fn(() => () => {}),
      onDataChanged: vi.fn(() => () => {}),
    },
    diary: {
      list: vi.fn(async () => []),
      getSnapshot: vi.fn(),
      save: vi.fn(),
      delete: vi.fn(),
      listConflicts: vi.fn(async () => []),
      resolveConflict: vi.fn(),
      reconcileMirror: vi.fn(),
      saveDraft: vi.fn(),
      loadDraft: vi.fn(),
      clearDraft: vi.fn(),
      listDrafts: vi.fn(async () => []),
      saveConflictIntent: vi.fn(),
      loadConflictIntent: vi.fn(),
      listConflictIntents: vi.fn(async () => []),
      clearConflictIntent: vi.fn(),
    },
    media: {
      list: vi.fn(async () => []),
      pickAndUpload: vi.fn(),
      uploadFromClipboard: vi.fn(),
      uploadBytes: vi.fn(),
      delete: vi.fn(),
      updateTranscript: vi.fn(),
      updateSortOrder: vi.fn(),
    },
    mood: {
      listEntries: vi.fn(async () => [existingEntry]),
      createEntry,
      updateEntry,
      deleteEntry: vi.fn(),
      listWords: vi.fn(async () => []),
      createWord: vi.fn(),
      updateWord: vi.fn(),
      reorderWords: vi.fn(async () => []),
      deleteWord: vi.fn(),
      listFactors: vi.fn(async () => []),
      createFactor: vi.fn(),
      updateFactor: vi.fn(),
      reorderFactors: vi.fn(async () => []),
      deleteFactor: vi.fn(),
    },
    values: {
      getUniverse: vi.fn(async () => ({ values: [], filaments: [] })),
      createValue: vi.fn(),
      updateValue: vi.fn(),
      deleteValue: vi.fn(),
      createScenario: vi.fn(),
      updateScenario: vi.fn(),
      deleteScenario: vi.fn(),
      createFilament: vi.fn(),
      deleteFilament: vi.fn(),
    },
    records: { load: vi.fn(), change: vi.fn() },
    commitments: {
      list: vi.fn(async () => ({ items: [], total: 0 })),
      create: vi.fn(),
      update: vi.fn(),
      delete: vi.fn(),
    },
    shell: { openExternalSafe: vi.fn(async () => ({ opened: true })) },
    window: {
      onFlushBeforeQuit: vi.fn(() => () => {}),
      confirmQuitReady: vi.fn(async () => {}),
      onFocusRevalidate: vi.fn(() => () => {}),
    },
  };
  return { bridge, createEntry, updateEntry };
}

describe('Cross-timezone & midnight rollover UI regressions', () => {
  beforeEach(() => {
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null);
    useBackendStatusStore.getState().setStatus({
      state: 'ready',
      connectionGen: 1,
      instanceId: 'win#a1b2c3d4e5f6',
      mirrorEnabled: false,
      syncEnabled: false,
      errorCode: null,
      errorDetail: null,
    });
  });

  afterEach(() => {
    vi.useRealTimers();
    delete window.lifeprism;
    vi.restoreAllMocks();
  });

  it('DiaryConflictDrawer displays source_updated_at in local timezone instead of slicing raw UTC', () => {
    const utcStamp = '2026-05-01T17:30:45.000000Z';
    const expectedLocal = formatLocalDateTime(utcStamp, { seconds: true });
    const conflict: DiaryConflictCopyDto = {
      id: 'cf-1',
      diary_date: '2026-05-02',
      content_md: '来自 iOS 的修订',
      content_hash: 'a'.repeat(64),
      source_device: 'ios#phone',
      source_updated_at: utcStamp,
      resolved_at: null,
      is_resolved: false,
      created_at: utcStamp,
      updated_at: utcStamp,
    };

    render(
      <DiaryConflictDrawer
        isOpen
        dateKey="2026-05-02"
        currentContentMd="本地主正文"
        occConflict={null}
        divergedEntry={null}
        recoveryConflict={null}
        conflictCopies={[conflict]}
        resolving={false}
        resolutionError={null}
        onClose={vi.fn()}
        onResolveOcc={vi.fn()}
        onResolveRecoveryConflict={vi.fn()}
        onResolveCopy={vi.fn()}
      />,
    );

    expect(screen.getByText(`ios#phone · ${expectedLocal}`)).toBeInTheDocument();
  });

  it('useToday and useFollowTodayDate advance automatically across local midnight without overriding historical picks', () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date(2026, 4, 1, 23, 59, 50));

    const { rerender } = render(<TodayProbe />);
    expect(screen.getByTestId('probe-today')).toHaveTextContent('2026-05-01');
    expect(screen.getByTestId('probe-date')).toHaveTextContent('2026-05-01');

    // Cross local midnight -> both today and date following today roll over to 2026-05-02.
    act(() => {
      vi.advanceTimersByTime(35_000);
    });
    expect(screen.getByTestId('probe-today')).toHaveTextContent('2026-05-02');
    expect(screen.getByTestId('probe-date')).toHaveTextContent('2026-05-02');

    // User manually picks a historical date; crossing another midnight must NOT hijack it.
    fireEvent.click(screen.getByText('pick-old'));
    expect(screen.getByTestId('probe-date')).toHaveTextContent('2026-04-20');

    act(() => {
      vi.setSystemTime(new Date(2026, 4, 3, 0, 1, 0));
      vi.advanceTimersByTime(31_000);
    });
    rerender(<TodayProbe />);
    expect(screen.getByTestId('probe-today')).toHaveTextContent('2026-05-03');
    expect(screen.getByTestId('probe-date')).toHaveTextContent('2026-04-20');
  });

  it('MoodPage does not submit stale mount-time occurredAt after midnight rollover and preserves sub-minute precision on edit', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date(2026, 4, 1, 23, 50, 0));

    const preciseOccurredAt = new Date(2026, 4, 1, 21, 15, 42, 123).toISOString().replace('Z', '000Z');
    const existingEntry: MoodEntryDto = {
      id: 'mood-precise',
      score: 72,
      mood_words: [],
      factors: [],
      content: '旧备注',
      occurred_at: preciseOccurredAt,
      created_at: preciseOccurredAt,
      updated_at: preciseOccurredAt,
      updated_by: 'win#a1b2c3d4e5f6',
      sync_seq: 5,
    };

    const { bridge, createEntry, updateEntry } = createMinimalMoodBridge(existingEntry);
    window.lifeprism = bridge;

    const queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
    render(
      <QueryClientProvider client={queryClient}>
        <MoodPage
          params={{}}
          nav={{
            visitId: 'visit-mood-tz',
            canGoBack: false,
            backLabel: '',
            pushTarget: vi.fn(),
            replaceTarget: vi.fn(),
            goBack: vi.fn(),
            selectSpace: vi.fn(),
          }}
        />
      </QueryClientProvider>,
    );

    // Advance 20 minutes across local midnight to 2026-05-02 00:10.
    act(() => {
      vi.advanceTimersByTime(20 * 60 * 1000);
    });

    // Step 1 -> Step 2 -> click Step 2 "直接保存" without touching the hidden time input.
    fireEvent.click(screen.getByTestId('mood-step1-next-btn'));
    fireEvent.click(screen.getByRole('button', { name: '直接保存' }));
    await act(async () => {
      await Promise.resolve();
    });

    expect(createEntry).toHaveBeenCalledTimes(1);
    expect(createEntry.mock.calls[0]?.[0]?.occurredAt).toBeUndefined();

    // Switch to record view, edit existing entry note WITHOUT changing time input -> keep exact seconds/microseconds.
    fireEvent.click(screen.getByTestId('mood-nav-record'));
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    const editBtn = screen.getByLabelText('编辑心情记录');
    fireEvent.click(editBtn);

    fireEvent.change(screen.getByLabelText('心情备注'), { target: { value: '只改了备注' } });
    fireEvent.click(screen.getByTestId('mood-submit-btn'));
    await act(async () => {
      await Promise.resolve();
    });

    expect(updateEntry).toHaveBeenCalledTimes(1);
    expect(updateEntry.mock.calls[0]?.[0]?.occurredAt).toBe(preciseOccurredAt);
  });
});
