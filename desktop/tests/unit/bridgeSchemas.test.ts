import { describe, expect, it } from 'vitest';
import {
  diaryConflictIntentSchema,
  diaryDeleteRequestSchema,
  diaryDraftClearSchema,
  diaryDraftLookupSchema,
  diaryDraftSaveSchema,
  diarySaveRequestSchema,
} from '@bridge/schemas';

describe('IPC Zod schemas match real backend identifier formats', () => {
  // Backend Database._ensure_instance_meta generates `<device_prefix>#<12hex>` (e.g. `win#9a4c1e8b2f01`)
  const realInstanceId = 'win#9a4c1e8b2f01';

  it('accepts real backend instance_id containing "#" across all diary/draft/conflict IPC schemas', () => {
    expect(
      diarySaveRequestSchema.parse({
        date: '2026-12-15',
        contentMd: '# 今日随笔\n测试保存。',
        expectedState: 'absent',
        expectedSyncSeq: 0,
        expectedInstanceId: realInstanceId,
        connectionGen: 1,
      }).expectedInstanceId,
    ).toBe(realInstanceId);

    expect(
      diaryDeleteRequestSchema.parse({
        date: '2026-12-15',
        expectedState: 'active',
        expectedSyncSeq: 1,
        expectedInstanceId: realInstanceId,
        connectionGen: 1,
      }).expectedInstanceId,
    ).toBe(realInstanceId);

    expect(
      diaryDraftSaveSchema.parse({
        instanceId: realInstanceId,
        date: '2026-12-15',
        sessionId: 'sess-123456',
        revision: 1,
        contentMd: '草稿内容',
        baseState: 'absent',
        baseSyncSeq: 0,
      }).instanceId,
    ).toBe(realInstanceId);

    expect(
      diaryDraftLookupSchema.parse({
        instanceId: realInstanceId,
        date: '2026-12-15',
      }).instanceId,
    ).toBe(realInstanceId);

    expect(
      diaryDraftClearSchema.parse({
        instanceId: realInstanceId,
        date: '2026-12-15',
        maxRevision: 1,
      }).instanceId,
    ).toBe(realInstanceId);

    expect(
      diaryConflictIntentSchema.parse({
        instanceId: realInstanceId,
        date: '2026-12-15',
        conflictId: 'cf-0123456789abcdef01234567',
        conflictContentHash: 'a'.repeat(64),
        action: 'append',
        baseState: 'active',
        baseSyncSeq: 2,
        targetContentMd: '合并正文',
        targetContentHash: 'b'.repeat(64),
        stage: 'planned',
        confirmedSyncSeq: null,
      }).instanceId,
    ).toBe(realInstanceId);
  });

  it('still rejects whitespace, control characters, and empty strings in expectedInstanceId', () => {
    for (const bad of ['', '   ', 'win#abc def', 'win#abc\ndef', 'win#abc\x00']) {
      expect(
        diarySaveRequestSchema.safeParse({
          date: '2026-12-15',
          contentMd: 'x',
          expectedState: 'absent',
          expectedSyncSeq: 0,
          expectedInstanceId: bad,
          connectionGen: 1,
        }).success,
      ).toBe(false);
    }
  });
});
