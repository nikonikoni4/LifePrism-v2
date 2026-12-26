import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import type {
  MediaAttachmentDto,
  MediaOwnerType,
  MediaUploadBytesItemDto,
} from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { mediaAdapter } from '@renderer/platform/mediaAdapter';

export const mediaKeys = {
  all: (instanceId: string | null) => ['media', instanceId ?? 'none'] as const,
  ownerType: (instanceId: string | null, ownerType: MediaOwnerType) =>
    ['media', instanceId ?? 'none', ownerType] as const,
  ownerTypeIds: (instanceId: string | null, ownerType: MediaOwnerType, ownerIds: string[]) =>
    ['media', instanceId ?? 'none', ownerType, ownerIds] as const,
  owner: (instanceId: string | null, ownerType: MediaOwnerType, ownerId: string) =>
    ['media', instanceId ?? 'none', ownerType, ownerId] as const,
};

export function useOwnerMedia(
  ownerType: MediaOwnerType,
  ownerId: string,
  options?: { enabled?: boolean; staleTime?: number },
) {
  const status = useBackendStatusStore((s) => s.status);
  const enabled =
    (options?.enabled ?? true) &&
    status.state === 'ready' &&
    Boolean(status.instanceId) &&
    Boolean(ownerId);

  return useQuery<MediaAttachmentDto[]>({
    queryKey: mediaKeys.owner(status.instanceId, ownerType, ownerId),
    queryFn: () => mediaAdapter.list({ ownerType, ownerId }),
    enabled,
    staleTime: options?.staleTime ?? 15_000,
  });
}

export function useOwnerTypeMedia(
  ownerType: MediaOwnerType,
  options?: { enabled?: boolean; ownerIds?: string[] },
) {
  const status = useBackendStatusStore((s) => s.status);
  const enabled =
    (options?.enabled ?? true) && status.state === 'ready' && Boolean(status.instanceId);

  return useQuery<MediaAttachmentDto[]>({
    queryKey: options?.ownerIds
      ? mediaKeys.ownerTypeIds(status.instanceId, ownerType, options.ownerIds)
      : mediaKeys.ownerType(status.instanceId, ownerType),
    queryFn: () => mediaAdapter.list({ ownerType, ownerIds: options?.ownerIds }),
    enabled,
    staleTime: 15_000,
  });
}

export function usePickAndUploadMedia(ownerType: MediaOwnerType, ownerId: string) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (startSortOrder: number) =>
      mediaAdapter.pickAndUpload({
        ownerType,
        ownerId,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
        startSortOrder,
      }),
    onSuccess: (res) => {
      if (ownerType !== 'custom_record' && res.ok && !res.cancelled && res.items.length > 0) {
        void queryClient.invalidateQueries({
          queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
        });
      }
    },
  });
}

export function useUploadClipboardMedia(ownerType: MediaOwnerType, ownerId: string) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (startSortOrder: number) =>
      mediaAdapter.uploadFromClipboard({
        ownerType,
        ownerId,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
        startSortOrder,
      }),
    onSuccess: (res) => {
      if (ownerType !== 'custom_record' && res.ok && !res.empty && res.items.length > 0) {
        void queryClient.invalidateQueries({
          queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
        });
      }
    },
  });
}

export function useUploadMediaBytes(ownerType: MediaOwnerType, ownerId: string) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (payload: { startSortOrder: number; items: MediaUploadBytesItemDto[] }) =>
      mediaAdapter.uploadBytes({
        ownerType,
        ownerId,
        connectionGen: status.connectionGen,
        expectedInstanceId: status.instanceId ?? undefined,
        startSortOrder: payload.startSortOrder,
        items: payload.items,
      }),
    onSuccess: (res) => {
      if (ownerType !== 'custom_record' && res.ok && !res.empty && res.items.length > 0) {
        void queryClient.invalidateQueries({
          queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
        });
      }
    },
  });
}

export function useDeleteMedia(ownerType: MediaOwnerType, _ownerId: string, stagedOnly = false) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: (attachmentId: string) =>
      mediaAdapter.delete(attachmentId, status.connectionGen, status.instanceId ?? undefined, stagedOnly),
    onSuccess: () => {
      if (stagedOnly) return;
      void queryClient.invalidateQueries({
        queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
      });
    },
  });
}

export function useCleanupOwnerMedia(ownerType: MediaOwnerType) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: async (ownerId: string) => {
      if (!ownerId || status.state !== 'ready') return 0;
      const items = await mediaAdapter.list({ ownerType, ownerId });
      let deleted = 0;
      for (const item of items) {
        await mediaAdapter.delete(item.id, status.connectionGen, status.instanceId ?? undefined);
        deleted += 1;
      }
      return deleted;
    },
    onSettled: () => {
      void queryClient.invalidateQueries({
        queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
      });
    },
  });
}

export function useReorderMedia(ownerType: MediaOwnerType, _ownerId: string) {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);

  return useMutation({
    mutationFn: async (updates: Array<{ id: string; sortOrder: number }>) => {
      for (const item of updates) {
        await mediaAdapter.updateSortOrder(
          item.id,
          item.sortOrder,
          status.connectionGen,
          status.instanceId ?? undefined,
        );
      }
    },
    onSettled: () => {
      void queryClient.invalidateQueries({
        queryKey: mediaKeys.ownerType(status.instanceId, ownerType),
      });
    },
  });
}

export function buildMediaContentUrl(connectionGen: number, attachmentId: string): string {
  return mediaAdapter.buildContentUrl(connectionGen, attachmentId);
}
