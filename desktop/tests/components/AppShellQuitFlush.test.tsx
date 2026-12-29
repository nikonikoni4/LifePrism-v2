import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, DiaryEntryDto, QuitFlushRequestDto } from '@bridge/types';
import { AppShell } from '@renderer/app/AppShell';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { windowDiarySessionRegistry } from '@renderer/features/diary/editorSession';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

describe('AppShell quit-flush persistence across space switching (P0-04 / LC-01)', () => {
  beforeEach(() => {
    windowDiarySessionRegistry.clearForInstanceChange(null);
  });

  afterEach(() => {
    delete window.lifeprism;
  });

  it('still flushes unsaved diary edits after user navigates away from DiaryPage to Home', async () => {
    let flushListener: ((req: QuitFlushRequestDto) => void) | null = null;
    const saveDraft = vi.fn(async (i) => ({
      saved: true,
      revision: i.revision,
      protectedByOs: true,
      error: null,
    }));
    const saveDiary = vi.fn(async (input) => ({
      ok: true as const,
      entry: {
        date: input.date,
        content_md: input.contentMd,
        content_hash: 'h2',
        word_count: input.contentMd.length,
        created_at: '2026-12-15T00:00:00.000000Z',
        updated_at: '2026-12-15T00:01:00.000000Z',
        updated_by: 'win#a1b2c3d4e5f6',
        sync_seq: 2,
        instance_id: 'win#a1b2c3d4e5f6',
        mirror_status: 'disabled' as const,
        mirror_error_code: null,
        mirror_error: null,
      },
    }));
    const confirmQuitReady = vi.fn(async () => {});

    const initialEntry: DiaryEntryDto = {
      date: '2026-12-15',
      content_md: '初始内容',
      content_hash: 'h1',
      word_count: 4,
      created_at: '2026-12-15T00:00:00.000000Z',
      updated_at: '2026-12-15T00:00:00.000000Z',
      updated_by: 'win#a1b2c3d4e5f6',
      sync_seq: 1,
      instance_id: 'win#a1b2c3d4e5f6',
    };

    const health = {
      instance_id: 'win#a1b2c3d4e5f6', sync_revisions: { media: 1 },
      current_sync_seq: 2, status: 'ok', registered_tables: [], mirror_enabled: false,
      mirror_pending_count: 0, mirror_review_count: 0, mirror_errors: {},
    };
    let remoteEntry = initialEntry;
    const mockBridge: DesktopBridgeApi = {
      home: vi.fn().mockResolvedValue(null),
      activity: vi.fn().mockImplementation(async (cmd) =>
        cmd.kind === 'categories' ? [] : { items: [], total: 0 },
      ),
      habits: vi.fn(),
      timeBlocks: vi.fn().mockResolvedValue({ items: [], total: 0 }),
      settings: vi.fn().mockResolvedValue(null),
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
          syncEnabled: true,
          errorCode: null,
          errorDetail: null,
        })),
        getHealth: vi.fn().mockResolvedValue(health),
        restart: vi.fn(),
        onStatusChanged: vi.fn(() => () => {}),
        onDataChanged: vi.fn(() => () => {}),
      },
      diary: {
        list: vi.fn(async () => [initialEntry]),
        getSnapshot: vi.fn(async (date) => ({
          state: 'active' as const,
          date,
          instanceId: 'win#a1b2c3d4e5f6',
          syncSeq: remoteEntry.sync_seq,
          entry: { ...remoteEntry, date },
        })),
        save: saveDiary,
        delete: vi.fn(),
        listConflicts: vi.fn(async () => []),
        resolveConflict: vi.fn(),
        reconcileMirror: vi.fn(async () => ({ actions: {}, errors: {} })),
        saveDraft,
        loadDraft: vi.fn(async () => ({ status: 'not_found' as const, draft: null, error: null })),
        clearDraft: vi.fn(async () => ({ cleared: true })),
        listDrafts: vi.fn(async () => []),
        saveConflictIntent: vi.fn(async () => ({ saved: true, protectedByOs: true, error: null })),
        loadConflictIntent: vi.fn(async () => null),
        listConflictIntents: vi.fn(async () => []),
        clearConflictIntent: vi.fn(async () => ({ cleared: true })),
      },
      media: {
        list: vi.fn(async () => []),
        pickAndUpload: vi.fn(async () => ({ ok: true as const, cancelled: true as const, items: [] as [] })),
        uploadFromClipboard: vi.fn(async () => ({
          ok: true as const,
          empty: true as const,
          items: [] as [],
          failures: [] as [],
        })),
        uploadBytes: vi.fn(async () => ({
          ok: true as const,
          empty: false as const,
          items: [],
          failures: [],
        })),
        delete: vi.fn(),
        updateSortOrder: vi.fn(),
        updateTranscript: vi.fn(),
      },
      mood: {
        listEntries: vi.fn(async () => []),
        createEntry: vi.fn(),
        updateEntry: vi.fn(),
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
        getUniverse: vi.fn().mockResolvedValue({ values: [], filaments: [] }),
        createValue: vi.fn(),
        updateValue: vi.fn(),
        deleteValue: vi.fn(),
        createScenario: vi.fn(),
        updateScenario: vi.fn(),
        deleteScenario: vi.fn(),
        createFilament: vi.fn(),
        deleteFilament: vi.fn(),
      },
      records: { load: vi.fn().mockResolvedValue({types: [], entries: []}), change: vi.fn() },
      commitments: {
        list: vi.fn().mockResolvedValue({ items: [], total: 0 }),
        create: vi.fn(),
        update: vi.fn(),
        delete: vi.fn(),
      },
      shell: { openExternalSafe: vi.fn(async () => ({ opened: true })) },
      window: {
        onFlushBeforeQuit: vi.fn((listener) => {
          flushListener = listener;
          return () => {
            flushListener = null;
          };
        }),
        confirmQuitReady,
        onFocusRevalidate: vi.fn(() => () => {}),
      },
    };
    window.lifeprism = mockBridge;
    useBackendStatusStore.getState().setStatus({
      state: 'ready',
      connectionGen: 1,
      instanceId: 'win#a1b2c3d4e5f6',
      mirrorEnabled: false,
      syncEnabled: true,
      errorCode: null,
      errorDetail: null,
    });

    const qc = createAppQueryClient();
    const mediaKey = ['media', 'win#a1b2c3d4e5f6', 'custom_record', 'old'];
    qc.setQueryData(mediaKey, []);
    render(
      <QueryClientProvider client={qc}>
        <AppShell />
      </QueryClientProvider>,
    );

    // 1. Navigate directly from the home widget into Diary
    fireEvent.click(await screen.findByRole('button', { name: '打开今日日记' }, { timeout: 10000 }));

    await waitFor(
      () => {
        expect(screen.getByTestId('diary-page')).toBeInTheDocument();
      },
      { timeout: 10_000 },
    );
    await waitFor(
      () => {
        expect(screen.getByText('初始内容')).toBeInTheDocument();
      },
      { timeout: 5_000 },
    );

    // An incoming page must update an open clean snapshot as well as the diary index.
    const habitsKey = ['habits', health.instance_id];
    const valuesKey = ['values', health.instance_id, 'home'];
    const commitmentsKey = ['commitments', health.instance_id, 'home'];
    const unrelatedKey = ['values', 'other-instance', 'home'];
    for (const key of [habitsKey, valuesKey, commitmentsKey, unrelatedKey]) qc.setQueryData(key, []);
    remoteEntry = { ...initialEntry, sync_seq: 2, content_md: '手机已更新', content_hash: 'phone-2' };
    vi.mocked(mockBridge.backend.getHealth).mockResolvedValue({
      ...health, sync_revisions: { diary: 1, media: 1, values: 1, commitments: 1, habits: 1 },
    });
    await qc.refetchQueries({ queryKey: ['incomingSync'] });
    await screen.findByText('手机已更新');
    expect(qc.getQueryState(habitsKey)?.isInvalidated).toBe(true);
    expect(qc.getQueryState(valuesKey)?.isInvalidated).toBe(true);
    expect(qc.getQueryState(commitmentsKey)?.isInvalidated).toBe(true);
    expect(qc.getQueryState(unrelatedKey)?.isInvalidated).toBe(false);

    // 2. Edit diary immediately (before 300ms draft debounce fires)
    fireEvent.click(screen.getByRole('tab', { name: '编辑' }));
    const textarea = screen.getByLabelText('日记正文（纯 Markdown）');
    fireEvent.change(textarea, { target: { value: '切页前刚输入的最后一段话' } });

    // A push may arrive without settings or a sync widget mounted.
    await waitFor(() => expect(qc.getQueryState(mediaKey)?.isInvalidated).toBe(true));
    qc.setQueryData(mediaKey, []);
    remoteEntry = { ...initialEntry, sync_seq: 3, content_md: '手机又更新', content_hash: 'phone-3' };
    vi.mocked(mockBridge.backend.getHealth).mockResolvedValue({
      ...health, sync_revisions: { diary: 2, media: 1, values: 1, commitments: 1, habits: 1 },
    });
    await qc.refetchQueries({ queryKey: ['incomingSync'] });
    await waitFor(() => expect(useBackendStatusStore.getState().revisions?.diary).toBe(2));
    expect(qc.getQueryState(mediaKey)?.isInvalidated).toBe(false);
    const date = vi.mocked(mockBridge.diary.getSnapshot).mock.calls[0]?.[0];
    if (!date) throw new Error('Expected an active diary snapshot');
    await waitFor(() => expect(qc.getQueryData(['diary', health.instance_id, 'snapshot', date]))
      .toMatchObject({ syncSeq: 3 }));
    expect(windowDiarySessionRegistry.get(health.instance_id, date)?.getState().baseSyncSeq).toBe(2);
    expect(textarea).toHaveValue('切页前刚输入的最后一段话');

    // 3. Switch Dock immediately to Home (unmounting DiaryPage!)
    fireEvent.click(screen.getByTestId('dock-item-home'));
    await waitFor(() => {
      expect(screen.queryByTestId('diary-page')).not.toBeInTheDocument();
    });

    // 4. Trigger quit flush from Main
    expect(flushListener).not.toBeNull();
    flushListener!({ requestId: 'quit-req-1' });

    await waitFor(() => {
      expect(confirmQuitReady).toHaveBeenCalledWith('quit-req-1', true, undefined);
    });
    // Draft protection MUST have run even though DiaryPage was unmounted!
    expect(saveDraft).toHaveBeenCalledWith(
      expect.objectContaining({
        contentMd: '切页前刚输入的最后一段话',
      }),
    );
  });
});
