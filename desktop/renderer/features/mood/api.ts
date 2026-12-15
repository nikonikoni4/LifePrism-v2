import { useMutation, useQuery, useQueryClient, type QueryClient } from '@tanstack/react-query';
import type {
  MoodEntryDto,
  MoodFactorDto,
  MoodListEntriesParamsDto,
  MoodWordDto,
} from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { moodAdapter } from '@renderer/platform/moodAdapter';

export const moodKeys = {
  all: (instanceId: string | null) => ['mood', instanceId ?? 'none'] as const,
  entriesPrefix: (instanceId: string | null) => ['mood', instanceId ?? 'none', 'entries'] as const,
  entries: (instanceId: string | null, params?: MoodListEntriesParamsDto) =>
    ['mood', instanceId ?? 'none', 'entries', params ?? {}] as const,
  words: (instanceId: string | null) => ['mood', instanceId ?? 'none', 'words'] as const,
  factors: (instanceId: string | null) => ['mood', instanceId ?? 'none', 'factors'] as const,
};

export function invalidateMoodQueries(queryClient: QueryClient, instanceId: string | null): void {
  void queryClient.invalidateQueries({ queryKey: moodKeys.all(instanceId) });
}

export function useMoodEntries(params?: MoodListEntriesParamsDto) {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<MoodEntryDto[]>({
    queryKey: moodKeys.entries(status.instanceId, params),
    queryFn: () => moodAdapter.listEntries(params),
    enabled,
    staleTime: 15_000,
  });
}

export function useMoodWords() {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<MoodWordDto[]>({
    queryKey: moodKeys.words(status.instanceId),
    queryFn: () => moodAdapter.listWords(),
    enabled,
    staleTime: 30_000,
  });
}

export function useMoodFactors() {
  const status = useBackendStatusStore((s) => s.status);
  const enabled = status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<MoodFactorDto[]>({
    queryKey: moodKeys.factors(status.instanceId),
    queryFn: () => moodAdapter.listFactors(),
    enabled,
    staleTime: 30_000,
  });
}

export function useCreateMoodEntry() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: {
      id?: string;
      score: number;
      moodWords?: string[];
      factors?: string[];
      content?: string;
      occurredAt?: string;
    }) =>
      moodAdapter.createEntry({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      invalidateMoodQueries(queryClient, status.instanceId);
    },
  });
}

export function useUpdateMoodEntry() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: {
      entryId: string;
      score?: number;
      moodWords?: string[];
      factors?: string[];
      content?: string;
      occurredAt?: string;
    }) =>
      moodAdapter.updateEntry({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      invalidateMoodQueries(queryClient, status.instanceId);
    },
  });
}

export function useDeleteMoodEntry() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (entryId: string) =>
      moodAdapter.deleteEntry(entryId, status.connectionGen, status.instanceId ?? undefined),
    onSuccess: () => {
      invalidateMoodQueries(queryClient, status.instanceId);
    },
  });
}

export function useCreateMoodWord() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: {
      name: string;
      icon?: string;
      color?: string;
      suggestedScore?: number;
      sortOrder?: number;
    }) =>
      moodAdapter.createWord({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.words(status.instanceId) });
    },
  });
}

export function useUpdateMoodWord() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: {
      wordId: string;
      name?: string;
      icon?: string;
      color?: string;
      suggestedScore?: number;
      sortOrder?: number;
    }) =>
      moodAdapter.updateWord({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.words(status.instanceId) });
    },
  });
}

export function useReorderMoodWords() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (orderedIds: string[]) =>
      moodAdapter.reorderWords(
        orderedIds,
        status.connectionGen,
        status.instanceId ?? undefined,
      ),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.words(status.instanceId) });
    },
  });
}

export function useDeleteMoodWord() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (wordId: string) =>
      moodAdapter.deleteWord(wordId, status.connectionGen, status.instanceId ?? undefined),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.words(status.instanceId) });
    },
  });
}

export function useCreateMoodFactor() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: { name: string; sortOrder?: number }) =>
      moodAdapter.createFactor({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.factors(status.instanceId) });
    },
  });
}

export function useUpdateMoodFactor() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (input: { factorId: string; name?: string; sortOrder?: number }) =>
      moodAdapter.updateFactor({
        ...input,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
      }),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.factors(status.instanceId) });
    },
  });
}

export function useReorderMoodFactors() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (orderedIds: string[]) =>
      moodAdapter.reorderFactors(
        orderedIds,
        status.connectionGen,
        status.instanceId ?? undefined,
      ),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.factors(status.instanceId) });
    },
  });
}

export function useDeleteMoodFactor() {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (factorId: string) =>
      moodAdapter.deleteFactor(factorId, status.connectionGen, status.instanceId ?? undefined),
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: moodKeys.factors(status.instanceId) });
    },
  });
}
