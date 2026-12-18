import { useQuery } from '@tanstack/react-query';
import { recordsAdapter } from '@renderer/platform/recordsAdapter';

export function useRecords(instance: string, enabled = true) {
  return useQuery({
    queryKey: ['records', instance],
    queryFn: recordsAdapter.load,
    enabled,
  });
}
