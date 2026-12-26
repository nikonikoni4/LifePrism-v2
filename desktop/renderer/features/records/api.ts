import { useQuery } from '@tanstack/react-query';
import { recordsAdapter } from '@renderer/platform/recordsAdapter';
import type { RecordLoadOptions } from '@bridge/types';

export function useRecords(instance: string, options?: RecordLoadOptions, enabled = true) {
  return useQuery({
    queryKey: options?.entryId
      ? ['records', instance, 'entry', options.entryId]
      : ['records', instance, options?.startTime ?? '', options?.endTime ?? ''],
    queryFn: () => recordsAdapter.load(options),
    enabled,
  });
}
