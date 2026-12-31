import type { ComponentProps } from 'react';
import { DiaryConflictDrawer } from '@renderer/features/diary/DiaryConflictDrawer';
import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, DiaryEntryDto, DiarySnapshotDto } from '@bridge/types';
import { createAppQueryClient } from '@renderer/app/queryClient';
import DiaryPage from '@renderer/features/diary/DiaryPage';
import { windowDiarySessionRegistry } from '@renderer/features/diary/editorSession';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

function createMockBridge(initialEntry: DiaryEntryDto): DesktopBridgeApi {
  let stored: DiaryEntryDto | null = initialEntry;
  let seq = initialEntry.sync_seq;

  return {
    habits: vi.fn(),
    timeBlocks: vi.fn().mockResolvedValue({ items: [], total: 0 }),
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
      list: vi.fn(async (params) => {
        if (!stored) return [];
        if (params?.keyword && !stored.content_md.includes(params.keyword)) return [];
        return [stored];
      }),
      getSnapshot: vi.fn(async (date): Promise<DiarySnapshotDto> => {
        if (stored && stored.date === date) {
          return { state: 'active', date, instanceId: 'win#a1b2c3d4e5f6', syncSeq: seq, entry: stored };
        }
        return {
          state: 'absent',
          date,
          instanceId: 'win#a1b2c3d4e5f6',
          syncSeq: 0,
          deletedAt: null,
          entry: null,
        };
      }),
      save: vi.fn(async (input) => {
        seq += 1;
        stored = {
          date: input.date,
          content_md: input.contentMd,
          content_hash: `h-${seq}`,
          word_count: input.contentMd.replace(/\s/g, '').length,
          created_at: '2026-12-15T00:00:00.000000Z',
          updated_at: '2026-12-15T00:01:00.000000Z',
          updated_by: 'win#a1b2c3d4e5f6',
          sync_seq: seq,
          instance_id: 'win#a1b2c3d4e5f6',
        };
        return {
          ok: true as const,
          entry: {
            ...stored,
            mirror_status: 'disabled' as const,
            mirror_error_code: null,
            mirror_error: null,
          },
        };
      }),
      delete: vi.fn(),
      listConflicts: vi.fn(async () => []),
      resolveConflict: vi.fn(),
      reconcileMirror: vi.fn(async () => ({ actions: {}, errors: {} })),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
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
      pickAndUpload: vi.fn(async () => ({
        ok: true as const,
        cancelled: true as const,
        items: [] as [],
      })),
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
    home: vi.fn().mockResolvedValue(null),
    activity: vi.fn(),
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
    records: { load: vi.fn(), change: vi.fn() },
    commitments: {
      list: vi.fn().mockResolvedValue({ items: [], total: 0 }),
      create: vi.fn(),
      update: vi.fn(),
      delete: vi.fn(),
    },
    shell: {
      openExternalSafe: vi.fn(async () => ({ opened: true })),
    },
    window: {
      onFlushBeforeQuit: vi.fn(() => () => {}),
      confirmQuitReady: vi.fn(async () => {}),
      onFocusRevalidate: vi.fn(() => () => {}),
    },
  };
}

describe('DiaryPage integration with mock desktop bridge', () => {
  beforeEach(() => {
    windowDiarySessionRegistry.clearForInstanceChange(null);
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
    delete window.lifeprism;
  });

  it('loads diary from backend, switches to edit mode, renders top media strip, and saves', async () => {
    const initial: DiaryEntryDto = {
      date: '2026-12-15',
      content_md: '# 晨间散步\n风很轻，一切都很安静。',
      content_hash: 'h-1',
      word_count: 15,
      created_at: '2026-12-15T00:00:00.000000Z',
      updated_at: '2026-12-15T00:00:00.000000Z',
      updated_by: 'win#a1b2c3d4e5f6',
      sync_seq: 1,
      instance_id: 'win#a1b2c3d4e5f6',
    };
    const mockBridge = createMockBridge(initial);
    window.lifeprism = mockBridge;

    const qc = createAppQueryClient();
    render(
      <QueryClientProvider client={qc}>
        <DiaryPage
          params={{ date: '2026-12-15' }}
          nav={{
            visitId: 'v-1',
            canGoBack: true,
            backLabel: '心灵空间',
            pushTarget: vi.fn(),
            replaceTarget: vi.fn(),
            goBack: vi.fn(),
            selectSpace: vi.fn(),
          }}
        />
      </QueryClientProvider>,
    );

    // Wait for read view to display derived title & Markdown body
    await waitFor(() => {
      expect(screen.getByText('风很轻，一切都很安静。')).toBeInTheDocument();
    });

    // Switch to edit mode -> top MediaStrip appears + textarea editable
    fireEvent.click(screen.getByRole('tab', { name: '编辑' }));
    expect(screen.getByTestId('media-strip')).toBeInTheDocument();

    const textarea = screen.getByLabelText('日记正文（纯 Markdown）');
    fireEvent.change(textarea, { target: { value: '# 晨间散步\n补充一段傍晚感悟。' } });

    // Click immediate save -> calls mockBridge.diary.save with expectedSyncSeq=1
    fireEvent.click(screen.getByRole('button', { name: '立即保存' }));
    await waitFor(() => {
      expect(mockBridge.diary.save).toHaveBeenCalledWith(
        expect.objectContaining({
          date: '2026-12-15',
          contentMd: '# 晨间散步\n补充一段傍晚感悟。',
          expectedState: 'active',
          expectedSyncSeq: 1,
          expectedInstanceId: 'win#a1b2c3d4e5f6',
        }),
      );
    });
  });
});

describe('Diary version comparison', () => {
  const date = '2026-12-15';
  const timestamp = date + 'T12:00:00.000000Z';
  const copy = {
    id: 'copy-a', diary_date: date, source_device: '测试手机', content_md: '另一份正文',
    content_hash: 'test', source_updated_at: timestamp, created_at: timestamp, updated_at: timestamp,
    is_resolved: false, resolved_at: null,
  };
  const base: ComponentProps<typeof DiaryConflictDrawer> = {
    isOpen: true, dateKey: date, currentContentMd: '本地正文', conflictCopies: [],
    occConflict: null, divergedEntry: null, recoveryConflict: null, resolutionError: null,
    resolving: false, onResolveOcc: vi.fn(), onResolveCopy: vi.fn(),
    onResolveRecoveryConflict: vi.fn(), onClose: vi.fn(),
  };

  beforeEach(() => {
    Object.assign(HTMLDialogElement.prototype, {
      showModal(this: HTMLDialogElement) { this.open = true; },
      close(this: HTMLDialogElement) { this.open = false; },
    });
    vi.clearAllMocks();
  });

  const button = (name: string) => screen.getByRole('button', { name });

  it('does not replace the diary on the first click and acts on the selected copy only', () => {
    const other = { ...copy, id: 'copy-b', source_device: '测试电脑', content_md: '另一台电脑的正文' };
    render(<DiaryConflictDrawer {...base} conflictCopies={[copy, other]} />);
    expect(screen.getByRole('dialog', { name: '日记版本对照' }).tagName).toBe('DIALOG');
    fireEvent.click(button('副本 2 · 测试电脑'));
    expect(button('副本 2 · 测试电脑')).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByText(other.content_md)).toBeVisible();
    fireEvent.click(button('用副本替换正文'));
    expect(base.onResolveCopy).not.toHaveBeenCalled();
    fireEvent.click(button('返回对照'));
    expect(base.onResolveCopy).not.toHaveBeenCalled();
    fireEvent.click(button('将副本追加到正文末尾'));
    fireEvent.click(button('确认追加'));
    expect(base.onResolveCopy).toHaveBeenCalledExactlyOnceWith(other, 'append');
    expect(base.onClose).not.toHaveBeenCalled();
  });

  it('distinguishes a deleted diary from a newer version when recovering a draft', () => {
    render(<DiaryConflictDrawer {...base} recoveryConflict={{
      draft: { instanceId: 'test', sessionId: 'session', date, revision: 2, contentMd: '本地正文',
        baseState: 'active', baseSyncSeq: 11, updatedAt: timestamp, protectedByOs: true },
      serverContentMd: '', serverState: 'deleted', serverSyncSeq: 12,
    }} />);
    expect(screen.queryByText(/sync_seq/)).toBeNull();
    expect(screen.getByText('原日记已删除')).toBeVisible();
    expect(screen.queryByRole('button', { name: '将草稿追加到正文末尾' })).toBeNull();
    fireEvent.click(button('用草稿重新创建日记'));
    expect(base.onResolveRecoveryConflict).not.toHaveBeenCalled();
    fireEvent.click(button('确认重新创建'));
    expect(base.onResolveRecoveryConflict).toHaveBeenCalledExactlyOnceWith('overwrite_server');
  });

  it('keeps a pending conflict open while a save is in progress and surfaces a failure', () => {
    render(<DiaryConflictDrawer {...base} conflictCopies={[copy]} resolving resolutionError="本次保存失败" />);
    expect(screen.getByRole('alert')).toHaveTextContent('本次保存失败');
    expect(button('关闭冲突对照')).toBeDisabled();
    expect(button('保留当前正文')).toBeDisabled();
    expect(button('用副本替换正文')).toBeDisabled();
    fireEvent(screen.getByRole('dialog'), new Event('cancel', { cancelable: true }));
    expect(base.onClose).not.toHaveBeenCalled();
  });
});
