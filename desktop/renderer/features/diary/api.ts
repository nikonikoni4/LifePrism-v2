import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import type { DiaryConflictCopyDto, DiaryEntryDto, DiarySnapshotDto } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { diaryAdapter } from '@renderer/platform/diaryAdapter';

export const diaryKeys = {
  all: (instanceId: string | null) => ['diary', instanceId ?? 'none'] as const,
  listPrefix: (instanceId: string | null) => ['diary', instanceId ?? 'none', 'list'] as const,
  list: (
    instanceId: string | null,
    params?: { startDate?: string; endDate?: string; keyword?: string },
  ) => ['diary', instanceId ?? 'none', 'list', params ?? {}] as const,
  snapshotPrefix: (instanceId: string | null) =>
    ['diary', instanceId ?? 'none', 'snapshot'] as const,
  snapshot: (instanceId: string | null, date: string) =>
    ['diary', instanceId ?? 'none', 'snapshot', date] as const,
  conflictsPrefix: (instanceId: string | null) =>
    ['diary', instanceId ?? 'none', 'conflicts'] as const,
  conflicts: (instanceId: string | null, diaryDate?: string, unresolvedOnly?: boolean) =>
    [
      'diary',
      instanceId ?? 'none',
      'conflicts',
      { diaryDate: diaryDate ?? null, unresolvedOnly: Boolean(unresolvedOnly) },
    ] as const,
};

export function useAllDiaries() {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<DiaryEntryDto[]>({
    queryKey: diaryKeys.list(status.instanceId),
    queryFn: () => diaryAdapter.list(),
    enabled,
    staleTime: 10_000,
  });
}

export function useDiarySearch(params: {
  keyword: string;
  startDate?: string;
  endDate?: string;
  enabled: boolean;
}) {
  const status = useBackendStatusStore((s) => s.status);
  const queryParams = {
    keyword: params.keyword.trim() || undefined,
    startDate: params.startDate || undefined,
    endDate: params.endDate || undefined,
  };
  const active =
    status.state === 'ready' &&
    Boolean(status.instanceId) &&
    params.enabled &&
    Boolean(queryParams.keyword || queryParams.startDate || queryParams.endDate);

  return useQuery<DiaryEntryDto[]>({
    queryKey: diaryKeys.list(status.instanceId, queryParams),
    queryFn: () => diaryAdapter.list(queryParams),
    enabled: active,
    staleTime: 5_000,
  });
}

export function useDiarySnapshot(date: string) {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId) && Boolean(date);

  return useQuery<DiarySnapshotDto>({
    queryKey: diaryKeys.snapshot(status.instanceId, date),
    queryFn: () => diaryAdapter.getSnapshot(date),
    enabled,
    staleTime: 0,
  });
}

export function useUnresolvedConflicts(diaryDate?: string) {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<DiaryConflictCopyDto[]>({
    queryKey: diaryKeys.conflicts(status.instanceId, diaryDate, true),
    queryFn: () => diaryAdapter.listConflicts({ diaryDate, unresolvedOnly: true }),
    enabled,
    staleTime: 5_000,
  });
}

export function invalidateDiaryQueries(
  queryClient: QueryClient,
  instanceId: string | null,
  dates?: string | readonly string[],
): void {
  void queryClient.invalidateQueries({ queryKey: diaryKeys.listPrefix(instanceId) });
  void queryClient.invalidateQueries({ queryKey: diaryKeys.conflictsPrefix(instanceId) });
  const dateList =
    typeof dates === 'string' ? [dates] : Array.isArray(dates) ? dates : [];
  for (const date of dateList) {
    if (date) {
      void queryClient.invalidateQueries({ queryKey: diaryKeys.snapshot(instanceId, date) });
    }
  }
}

export function useReconcileAllDiaryMirror() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);
  return useMutation({
    mutationFn: (force: boolean) =>
      diaryAdapter.reconcileMirror({
        force,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: (res) => {
      invalidateDiaryQueries(queryClient, status.instanceId, Object.keys(res.actions));
    },
  });
}
