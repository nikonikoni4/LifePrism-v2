import { useEffect } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import type { BackendStatusDto, DataChangeEventDto } from '@bridge/types';
import { backendAdapter } from '@renderer/platform/backendAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { appCatalog } from './catalog';

const scopes: DataChangeEventDto['scope'][] = [
  'diary', 'conflicts', 'media', 'records', 'mood', 'habits', 'time_blocks', 'values', 'commitments',
];

/** A committed page or file can arrive without a Windows request, even in an interrupted round. */
export function useIncomingSync(status: BackendStatusDto) {
  const client = useQueryClient();
  const { connectionGen, instanceId, syncEnabled, state } = status;
  const enabled = state === 'ready' && syncEnabled && Boolean(instanceId);
  const { data } = useQuery({
    queryKey: ['incomingSync', connectionGen, instanceId],
    queryFn: () => backendAdapter.getHealth(),
    enabled,
    refetchInterval: enabled ? 5000 : false,
    refetchOnWindowFocus: true,
    retry: false,
  });

  useEffect(() => {
    const { status: current, revisions } = useBackendStatusStore.getState();
    if (!enabled || !instanceId || data?.instance_id !== instanceId ||
        current.connectionGen !== connectionGen || current.instanceId !== instanceId) return;
    const next = data.sync_revisions;
    if (!next) return;
    const changed = scopes.filter((scope) => (next[scope] ?? 0) > (revisions[scope] ?? 0));
    if (!changed.length) return;
    useBackendStatusStore.setState({ revisions: next });
    for (const scope of changed) {
      for (const mod of appCatalog.modules) {
        mod.lifecycle?.onDataChanged?.({ scope, instanceId, connectionGen }, client);
      }
    }
  }, [data, connectionGen, instanceId, enabled, client]);
}
