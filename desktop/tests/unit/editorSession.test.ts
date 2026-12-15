import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type {
  DiarySaveOutcomeDto,
  DiarySaveRequestDto,
  DiarySaveResponseDto,
  DiarySnapshotDto,
} from '@bridge/types';
import {
  DiaryEditorSession,
  type DiarySessionTransport,
} from '@renderer/features/diary/editorSession';

function makeEntry(contentMd: string, syncSeq: number): DiarySaveResponseDto {
  return {
    date: '2026-12-15',
    content_md: contentMd,
    content_hash: `hash-${syncSeq}`,
    word_count: contentMd.replace(/\s/g, '').length,
    created_at: '2026-12-15T00:00:00.000000Z',
    updated_at: '2026-12-15T00:00:01.000000Z',
    updated_by: 'win-test',
    sync_seq: syncSeq,
    instance_id: 'win-test',
    mirror_status: 'synced',
    mirror_error_code: null,
    mirror_error: null,
  };
}

describe('DiaryEditorSession serialized write & OCC protection', () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it('serializes saves, preserves edits arriving in flight, and clears drafts only up to confirmed revision', async () => {
    let resolveFirstSave!: (val: DiarySaveOutcomeDto) => void;
    const savedPayloads: DiarySaveRequestDto[] = [];
    const clearedRevisions: Array<number | undefined> = [];

    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary: vi.fn((input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto> => {
        savedPayloads.push(input);
        if (savedPayloads.length === 1) {
          return new Promise<DiarySaveOutcomeDto>((r) => {
            resolveFirstSave = r;
          });
        }
        return Promise.resolve({
          ok: true,
          entry: makeEntry(input.contentMd, 19),
        });
      }),
      saveDraft: vi.fn(async (input) => ({
        saved: true,
        revision: input.revision,
        protectedByOs: true,
        error: null,
      })),
      clearDraft: vi.fn(async (p) => {
        clearedRevisions.push(p.maxRevision);
        return { cleared: true };
      }),
    };

    const initial: DiarySnapshotDto = {
      state: 'active',
      date: '2026-12-15',
      instanceId: 'win-test',
      syncSeq: 17,
      entry: makeEntry('初始正文', 17),
    };

    const session = new DiaryEditorSession(initial, transport, {
      timers: { saveDebounceMs: 500, saveMaxWaitMs: 2000, draftDebounceMs: 200, draftMaxWaitMs: 1000 },
    });

    // First edit -> triggers save #1 after 500ms
    session.updateContent('修订版本一');
    await vi.advanceTimersByTimeAsync(500);
    expect(savedPayloads).toHaveLength(1);
    expect(savedPayloads[0]?.expectedSyncSeq).toBe(17);
    expect(session.getState().inFlight).toBe(true);

    // User keeps typing while save #1 is still in flight -> must NOT fire concurrent save
    session.updateContent('修订版本二');
    await vi.advanceTimersByTimeAsync(600);
    expect(savedPayloads).toHaveLength(1);

    // Save #1 finishes as sync_seq=18 -> clears draft ONLY up to revision 1, then schedules save #2 on seq=18
    resolveFirstSave({ ok: true, entry: makeEntry('修订版本一', 18) });
    await vi.advanceTimersByTimeAsync(0);
    expect(clearedRevisions).toEqual([1]);
    expect(session.getState().baseSyncSeq).toBe(18);
    expect(session.getState().phase).toBe('dirty');

    // After debounce, save #2 commits '修订版本二' against expectedSyncSeq=18
    await vi.advanceTimersByTimeAsync(500);
    expect(savedPayloads).toHaveLength(2);
    expect(savedPayloads[1]?.expectedSyncSeq).toBe(18);
    expect(savedPayloads[1]?.contentMd).toBe('修订版本二');
    expect(session.getState().phase).toBe('saved');
    expect(session.getState().baseSyncSeq).toBe(19);
  });

  it('defers auto-save while IME composition is active', async () => {
    const saveDiary = vi.fn(async (input: DiarySaveRequestDto) => ({
      ok: true as const,
      entry: makeEntry(input.contentMd, 2),
    }));
    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary,
      saveDraft: vi.fn(async (i) => ({ saved: true, revision: i.revision, protectedByOs: true, error: null })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      { state: 'absent', date: '2026-12-15', instanceId: 'win-test', syncSeq: 0, deletedAt: null, entry: null },
      transport,
      { timers: { saveDebounceMs: 300, saveMaxWaitMs: 1000, draftDebounceMs: 100, draftMaxWaitMs: 500 } },
    );

    session.setComposing(true);
    session.updateContent('pin y');
    await vi.advanceTimersByTimeAsync(2000);
    expect(saveDiary).not.toHaveBeenCalled();

    session.setComposing(false);
    session.updateContent('拼音');
    await vi.advanceTimersByTimeAsync(350);
    expect(saveDiary).toHaveBeenCalledTimes(1);
    expect(saveDiary.mock.calls[0]?.[0].contentMd).toBe('拼音');
  });

  it('pauses on OCC 409 conflict without silently overwriting newer remote content', async () => {
    const saveDiary = vi.fn(async () => ({
      ok: false as const,
      kind: 'conflict' as const,
      code: 'STALE_VERSION',
      detail: '版本已过期',
      conflict: {
        resource_type: 'diary',
        resource_id: '2026-12-15',
        instance_id: 'win-test',
        expected_state: 'active' as const,
        expected_sync_seq: 10,
        expected_instance_id: 'win-test',
        current_state: 'active' as const,
        current_sync_seq: 11,
        deleted_at: null,
        latest: makeEntry('手机同步的新正文', 11),
      },
    }));

    const transport: DiarySessionTransport = {
      getConnectionGen: () => 1,
      saveDiary,
      saveDraft: vi.fn(async (i) => ({ saved: true, revision: i.revision, protectedByOs: true, error: null })),
      clearDraft: vi.fn(async () => ({ cleared: true })),
    };

    const session = new DiaryEditorSession(
      { state: 'active', date: '2026-12-15', instanceId: 'win-test', syncSeq: 10, entry: makeEntry('旧正文', 10) },
      transport,
      { timers: { saveDebounceMs: 200, saveMaxWaitMs: 1000, draftDebounceMs: 100, draftMaxWaitMs: 500 } },
    );

    session.updateContent('电脑端本地改写');
    await vi.advanceTimersByTimeAsync(250);

    expect(session.getState().phase).toBe('conflict');
    expect(session.getState().occConflict?.current_sync_seq).toBe(11);
    expect(session.getState().contentMd).toBe('电脑端本地改写');

    // Further typing while in conflict state MUST NOT auto-retry against stale seq!
    session.updateContent('电脑端本地改写（补充）');
    await vi.advanceTimersByTimeAsync(1500);
    expect(saveDiary).toHaveBeenCalledTimes(1);
  });
});
