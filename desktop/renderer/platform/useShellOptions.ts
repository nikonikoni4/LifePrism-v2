import { useQuery, useQueryClient } from '@tanstack/react-query';
import type { ShellKey } from '@bridge/settings';
import { requestSettings } from './settingsAdapter';

// Shell preferences are local IPC. They remain available while Python is offline.
const queryKey = ['settings', 'shell'] as const;

export function useShellOptions() {
  const client = useQueryClient();
  const query = useQuery({
    queryKey,
    queryFn: () => requestSettings({ kind: 'shell' }),
    refetchOnWindowFocus: true,
    retry: false,
  });

  async function update(key: ShellKey, enabled: boolean) {
    const saved = await requestSettings({ kind: 'setShell', key, enabled });
    // Also update generation-specific readers before an older response can win.
    await client.cancelQueries({ queryKey });
    client.setQueriesData({ queryKey }, saved);
  }

  return { data: query.data, error: query.error, update };
}
