import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type {
  DiaryDraftDto,
  DiarySaveOutcomeDto,
  DiarySaveRequestDto,
  DiarySaveResponseDto,
  DiarySnapshotDto,
} from '@bridge/types';
import {
  DiaryEditorSession,
  type DiarySessionTransport,
} from '@renderer/features/diary/editorSession';

function makeEntry(contentMd: string, syncSeq: number, date = '2026-12-15'): DiarySaveResponseDto {
  return {
    date,
    content_md: contentMd,
    content_hash: `hash-${syncSeq}`,
    word_count: contentMd.replace(/\s/g, '').length,
    created_at: `${date}T00:00:00.000000Z`,
    updated_at: `${date}T00:00:01.000000Z`,
    updated_by: 'win#a1b2c3d4e5f6',
    sync_seq: syncSeq,
    instance_id: 'win#a1b2c3d4e5f6',
    mirror_status: 'synced',
    mirror_error_code: null,
    mirror_error: null,
  };
}

describe('DiaryEditorSession reliability & data-safety reproductions (P0-01, P1-02, P1-03, P1-04)', () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('P0-01 / DS-01: applying an older recovery draft MUST NOT PUT against a newer server sync_seq', async () => {
    const saveDiary = vi.fn(async (input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto> => ({
      ok: true,
      entry: makeEntry(input.contentMd, input.expectedSyncSeq + 1),
    }));
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary,
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const currentServerSnapshot: DiarySnapshotDto = {
      state: 'active',
      date: '2026-12-15',
      instanceId: 'win#a1b2c3d4e5f6',
      syncSeq: 11,
      entry: makeEntry('其他设备更新后的正文 C', 11),
    };
    const oldDraft: DiaryDraftDto = {
      instanceId: 'win#a1b2c3d4e5f6',
      date: '2026-12-15',
      sessionId: 'sess-prev-crash',
      revision: 3,
      contentMd: '崩溃前的未提交草稿 B',
      baseState: 'active',
      baseSyncSeq: 10,
      updatedAt: '2026-12-15T01:00:00.000Z',
      protectedByOs: true,
    };

    const session = new DiaryEditorSession(currentServerSnapshot, transport, {
      recoveredDraft: oldDraft,
      timers: { saveDebounceMs: 100, saveMaxWaitMs: 500, draftDebounceMs: 50, draftMaxWaitMs: 200 },
    });

    session.applyRecoveredDraft();
    await vi.advanceTimersByTimeAsync(1000);
    await session.flushSaveNow();

    // Must enter recovery_conflict / paused state and NEVER overwrite seq=11!
    expect(saveDiary).not.toHaveBeenCalled();
    expect(session.isPausedForConflict()).toBe(true);
    expect(session.getState().baseSyncSeq).toBe(10);
  });

  it('P0-01 / DS-02: applying a recovery draft when server is now deleted MUST NOT auto-recreate', async () => {
    const saveDiary = vi.fn(async (input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto> => ({
      ok: true,
      entry: makeEntry(input.contentMd, 13),
    }));
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary,
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const deletedSnapshot: DiarySnapshotDto = {
      state: 'deleted',
      date: '2026-12-15',
      instanceId: 'win#a1b2c3d4e5f6',
      syncSeq: 12,
      deletedAt: '2026-12-15T02:00:00.000Z',
      entry: null,
    };
    const oldDraft: DiaryDraftDto = {
      instanceId: 'win#a1b2c3d4e5f6',
      date: '2026-12-15',
      sessionId: 'sess-prev-crash',
      revision: 2,
      contentMd: '崩溃前草稿',
      baseState: 'active',
      baseSyncSeq: 10,
      updatedAt: '2026-12-15T01:00:00.000Z',
      protectedByOs: true,
    };

    const session = new DiaryEditorSession(deletedSnapshot, transport, {
      recoveredDraft: oldDraft,
      timers: { saveDebounceMs: 100, saveMaxWaitMs: 500, draftDebounceMs: 50, draftMaxWaitMs: 200 },
    });

    session.applyRecoveredDraft();
    await vi.advanceTimersByTimeAsync(1000);
    await session.flushSaveNow();

    expect(saveDiary).not.toHaveBeenCalled();
    expect(session.isPausedForConflict()).toBe(true);
  });

  it('P0-01 / DS-03: typing while recovery banner is unresolved MUST keep pendingRecoveryDraft intact', () => {
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async (i) => ({ ok: true as const, entry: makeEntry(i.contentMd, 11) })),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const oldDraft: DiaryDraftDto = {
      instanceId: 'win#a1b2c3d4e5f6',
      date: '2026-12-15',
      sessionId: 'sess-old',
      revision: 4,
      contentMd: '待恢复草稿',
      baseState: 'active',
      baseSyncSeq: 10,
      updatedAt: '2026-12-15T01:00:00.000Z',
      protectedByOs: true,
    };
    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 10,
        entry: makeEntry('服务器正文', 10),
      },
      transport,
      { recoveredDraft: oldDraft },
    );

    session.updateContent('用户在未决定恢复前顺手打了一个字');
    expect(session.getState().pendingRecoveryDraft).not.toBeNull();
    expect(session.getState().pendingRecoveryDraft?.contentMd).toBe('待恢复草稿');
  });

  it('P1-02 / DS-04: A -> B (in-flight) -> undo back to A -> flushForQuit MUST wait and converge server to A', async () => {
    let resolveSaveB!: (val: DiarySaveOutcomeDto) => void;
    let serverContent = 'A';
    let serverSeq = 10;

    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn((input: DiarySaveRequestDto) => {
        if (input.contentMd === 'B') {
          return new Promise<DiarySaveOutcomeDto>((resolve) => {
            resolveSaveB = (val) => {
              if (val.ok) {
                serverContent = val.entry.content_md;
                serverSeq = val.entry.sync_seq;
              }
              resolve(val);
            };
          });
        }
        serverContent = input.contentMd;
        serverSeq += 1;
        return Promise.resolve({
          ok: true as const,
          entry: makeEntry(serverContent, serverSeq),
        });
      }),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 10,
        entry: makeEntry('A', 10),
      },
      transport,
      { timers: { saveDebounceMs: 100, saveMaxWaitMs: 500, draftDebounceMs: 50, draftMaxWaitMs: 200 } },
    );

    session.updateContent('B');
    await vi.advanceTimersByTimeAsync(100);
    expect(session.getState().inFlight).toBe(true);

    // User undoes back to A while save(B) is still in flight
    session.updateContent('A');
    expect(session.hasUnsavedChanges()).toBe(true);

    const quitPromise = session.flushForQuit();
    // Resolve in-flight B slightly later
    resolveSaveB({ ok: true, entry: makeEntry('B', 11) });
    const quitRes = await quitPromise;

    expect(quitRes.ok).toBe(true);
    expect(serverContent).toBe('A');
    expect(session.getState().savedContentMd).toBe('A');
  });

  it('P1-03 / LC-03: starting IME composition cancels pending draft timer and never saves raw pinyin', async () => {
    const saveDraft = vi.fn(async (i) => ({
      saved: true,
      revision: i.revision,
      protectedByOs: true,
      error: null,
    }));
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async (i) => ({ ok: true as const, entry: makeEntry(i.contentMd, 2) })),
      saveDraft,
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      {
        state: 'absent',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 0,
        deletedAt: null,
        entry: null,
      },
      transport,
      { timers: { saveDebounceMs: 500, saveMaxWaitMs: 2000, draftDebounceMs: 200, draftMaxWaitMs: 500 } },
    );

    // Edit stable text -> starts 200ms draft timer
    session.updateContent('你好');
    await vi.advanceTimersByTimeAsync(100);
    // Enter IME composition BEFORE draft timer fires
    session.setComposing(true);
    session.updateContent('你好shijie');
    await vi.advanceTimersByTimeAsync(1000);

    // Half-composed pinyin MUST NEVER have been persisted as draft!
    for (const call of saveDraft.mock.calls) {
      expect(call[0].contentMd).not.toContain('shijie');
    }
  });

  it('P1-03: rejected saveDiary promise MUST clear inFlight so editor never locks in saving state', async () => {
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async () => {
        throw new Error('IPC channel closed');
      }),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 1,
        entry: makeEntry('旧', 1),
      },
      transport,
    );

    session.updateContent('新');
    await session.flushSaveNow().catch(() => {});

    expect(session.getState().inFlight).toBe(false);
    expect(session.getState().phase).not.toBe('saving');
  });

  it('P1-04: stale remote snapshot with lower syncSeq MUST NOT roll back session version', () => {
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async (i) => ({ ok: true as const, entry: makeEntry(i.contentMd, 12) })),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 11,
        entry: makeEntry('版本 11 正文', 11),
      },
      transport,
    );

    // Late-arriving snapshot for seq 9 MUST be ignored
    session.reconcileRemoteSnapshot({
      state: 'active',
      date: '2026-12-15',
      instanceId: 'win#a1b2c3d4e5f6',
      syncSeq: 9,
      entry: makeEntry('过时版本 9 正文', 9),
    });

    expect(session.getState().baseSyncSeq).toBe(11);
    expect(session.getState().contentMd).toBe('版本 11 正文');
  });

  it('P0-03 / DS-10: delete returning deleted=false (external edit won) MUST preserve authoritative server body', async () => {
    const externalBody = '删除期间外部 .md 文件写入的新正文';
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async (i) => ({ ok: true as const, entry: makeEntry(i.contentMd, 13) })),
      deleteDiary: vi.fn(async () => ({
        ok: true as const,
        result: {
          date: '2026-12-15',
          deleted: false,
          resource_state: 'active' as const,
          sync_seq: 12,
          instance_id: 'win#a1b2c3d4e5f6',
          deleted_at: null,
          mirror_status: 'synced' as const,
          mirror_error_code: null,
          mirror_error: null,
        },
      })),
      getSnapshot: vi.fn(async () => ({
        state: 'active' as const,
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 12,
        entry: makeEntry(externalBody, 12),
      })),
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 10,
        entry: makeEntry('旧正文', 10),
      },
      transport,
    );

    const res = await session.deleteEntry();
    expect(res.deleted).toBe(false);
    expect(res.preservedExternal).toBe(true);
    expect(session.getState().baseState).toBe('active');
    expect(session.getState().baseSyncSeq).toBe(12);
    expect(session.getState().savedContentMd).toBe(externalBody);
    expect(session.getState().contentMd).toBe(externalBody);
    expect(session.getState().phase).toBe('mirror_diverged');
  });

  it('P0-02 / DS-08 & DS-09: conflict copy resolution resumes intent without double-append and aborts if main_confirmed or mirror diverges', async () => {
    let serverBody = '  indented main';
    let serverSeq = 10;
    let storedIntent: import('@bridge/types').DiaryConflictIntentDto | null = null;
    let resolveFailOnce = true;
    let putCount = 0;

    const copy = {
      id: 'copy-1',
      diary_date: '2026-12-15',
      content_md: '  indented copy',
      content_hash: 'copy-hash-1',
      source_device: 'ios-1',
      source_updated_at: '2026-12-15T01:00:00Z',
      resolved_at: null,
      is_resolved: false,
      created_at: '2026-12-15T01:00:00Z',
      updated_at: '2026-12-15T01:00:00Z',
    };

    const resolveConflict = vi.fn(async () => {
      if (resolveFailOnce) {
        resolveFailOnce = false;
        throw new Error('simulated crash before resolveConflict');
      }
      copy.is_resolved = true;
      return { ...copy, is_resolved: true };
    });

    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn(async (input) => {
        putCount += 1;
        serverBody = input.contentMd;
        serverSeq += 1;
        return { ok: true as const, entry: makeEntry(serverBody, serverSeq) };
      }),
      getSnapshot: vi.fn(async () => ({
        state: 'active' as const,
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: serverSeq,
        entry: makeEntry(serverBody, serverSeq),
      })),
      listConflicts: vi.fn(async () => [{ ...copy }]),
      resolveConflict,
      saveDraft: vi.fn(async (i) => ({
        saved: true,
        revision: i.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
      saveConflictIntent: vi.fn(async (intent) => {
        storedIntent = { ...intent, updatedAt: '2026-12-15T01:05:00Z' };
        return { saved: true, protectedByOs: true, error: null };
      }),
      loadConflictIntent: vi.fn(async () => storedIntent),
      clearConflictIntent: vi.fn(async () => {
        storedIntent = null;
        return { cleared: true };
      }),
    };

    const session = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 10,
        entry: makeEntry(serverBody, 10),
      },
      transport,
    );

    // Attempt 1: PUT succeeds, main_confirmed saved, then resolveConflict throws!
    const attempt1 = await session.resolveConflictCopy(copy, 'append');
    expect(attempt1.ok).toBe(false);
    expect(putCount).toBe(1);
    expect(serverBody).toBe('  indented main\n\n---\n\n  indented copy');
    expect(storedIntent).not.toBeNull();

    // Attempt 2: Retry MUST resume intent, MUST NOT PUT again (no double append!), and succeeds!
    const attempt2 = await session.resolveConflictCopy(copy, 'append');
    expect(attempt2.ok).toBe(true);
    expect(putCount).toBe(1);
    expect(serverBody).toBe('  indented main\n\n---\n\n  indented copy');
    expect(storedIntent).toBeNull();

    // DS-09: If mirror reconciliation alters PUT result body, MUST NOT call resolveConflict!
    const copy2 = { ...copy, id: 'copy-2', is_resolved: false };
    const resolveConflict2 = vi.fn();
    const divergedTransport: DiarySessionTransport = {
      ...transport,
      saveDiary: vi.fn(async () => ({
        ok: true as const,
        entry: makeEntry('EXTERNAL MIRROR OVERRODE BODY', 20),
      })),
      listConflicts: vi.fn(async () => [copy2]),
      resolveConflict: resolveConflict2,
      loadConflictIntent: vi.fn(async () => null),
    };
    const session2 = new DiaryEditorSession(
      {
        state: 'active',
        date: '2026-12-15',
        instanceId: 'win#a1b2c3d4e5f6',
        syncSeq: 11,
        entry: makeEntry('orig', 11),
      },
      divergedTransport,
    );
    const divergedRes = await session2.resolveConflictCopy(copy2, 'overwrite');
    expect(divergedRes.ok).toBe(false);
    expect(resolveConflict2).not.toHaveBeenCalled();
  });
});
