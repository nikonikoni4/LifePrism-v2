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

    const mockBridge: DesktopBridgeApi = {
      home: vi.fn().mockResolvedValue(null),
      activity: vi.fn().mockImplementation(async (cmd) =>
        cmd.kind === 'categories' ? [] : { items: [], total: 0 },
      ),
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
        list: vi.fn(async () => [initialEntry]),
        getSnapshot: vi.fn(async (date) => ({
          state: 'active' as const,
          date,
          instanceId: 'win#a1b2c3d4e5f6',
          syncSeq: 1,
          entry: { ...initialEntry, date },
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
      syncEnabled: false,
      errorCode: null,
      errorDetail: null,
    });

    const qc = createAppQueryClient();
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

    // 2. Edit diary immediately (before 300ms draft debounce fires)
    fireEvent.click(screen.getByRole('tab', { name: '编辑' }));
    const textarea = screen.getByLabelText('日记正文（纯 Markdown）');
    fireEvent.change(textarea, { target: { value: '切页前刚输入的最后一段话' } });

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
