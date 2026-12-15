import { describe, expect, it } from 'vitest';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { diaryKeys, invalidateDiaryQueries } from '@renderer/features/diary/api';

describe('Diary TanStack Query invalidation (P1-10 / AR-03)', () => {
  it('invalidates global unresolved conflicts query ({ diaryDate: null, unresolvedOnly: true }) and all affected dates', async () => {
    const qc = createAppQueryClient();
    const instanceId = 'win#a1b2c3d4e5f6';

    const globalUnresolvedKey = diaryKeys.conflicts(instanceId, undefined, true);
    const day1ConflictsKey = diaryKeys.conflicts(instanceId, '2026-12-14', true);
    const day2SnapKey = diaryKeys.snapshot(instanceId, '2026-12-15');

    qc.setQueryData(globalUnresolvedKey, []);
    qc.setQueryData(day1ConflictsKey, []);
    qc.setQueryData(day2SnapKey, { state: 'absent' });

    invalidateDiaryQueries(qc, instanceId, '2026-12-15');

    const globalState = qc.getQueryState(globalUnresolvedKey);
    const day1State = qc.getQueryState(day1ConflictsKey);
    const day2State = qc.getQueryState(day2SnapKey);

    expect(globalState?.isInvalidated).toBe(true);
    expect(day1State?.isInvalidated).toBe(true);
    expect(day2State?.isInvalidated).toBe(true);
  });
});
