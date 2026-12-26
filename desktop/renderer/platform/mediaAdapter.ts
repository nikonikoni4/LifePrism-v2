import { MEDIA_PROTOCOL_SCHEME } from '@bridge/channels';
import type {
  MediaAttachmentDto,
  MediaBatchUploadOutcomeDto,
  MediaDeleteResponseDto,
  MediaOwnerType,
  MediaPickUploadOutcomeDto,
  MediaUploadBytesItemDto,
} from '@bridge/types';
import { useBackendStatusStore } from './backendStore';
import { getDesktopBridge } from './bridge';

// Stay below the 500-owner IPC ceiling and keep the local HTTP request line short.
const OWNER_BATCH_SIZE = 100;

export const mediaAdapter = {
  async list(params: {
    ownerType: MediaOwnerType;
    ownerId?: string;
    ownerIds?: string[];
    includeDeleted?: boolean;
  }): Promise<MediaAttachmentDto[]> {
    if (!params.ownerIds) return getDesktopBridge().media.list(params);
    const owners = [...new Set(params.ownerIds)];
    const { instanceId, connectionGen } = useBackendStatusStore.getState().status;
    const rows: MediaAttachmentDto[] = [];
    for (let start = 0; start < owners.length; start += OWNER_BATCH_SIZE) {
      const ownerIds = owners.slice(start, start + OWNER_BATCH_SIZE);
      const batch = await getDesktopBridge().media.list({ ...params, ownerIds });
      const current = useBackendStatusStore.getState().status;
      if (current.instanceId !== instanceId || current.connectionGen !== connectionGen) {
        throw new Error('读取附件时连接已变化，请重试');
      }
      rows.push(...batch);
    }
    return rows;
  },
  pickAndUpload(params: {
    ownerType: MediaOwnerType;
    ownerId: string;
    connectionGen: number;
    expectedInstanceId?: string;
    startSortOrder?: number;
  }): Promise<MediaPickUploadOutcomeDto> {
    return getDesktopBridge().media.pickAndUpload(params);
  },
  uploadFromClipboard(params: {
    ownerType: MediaOwnerType;
    ownerId: string;
    connectionGen: number;
    expectedInstanceId?: string;
    startSortOrder?: number;
  }): Promise<MediaBatchUploadOutcomeDto> {
    return getDesktopBridge().media.uploadFromClipboard(params);
  },
  uploadBytes(params: {
    ownerType: MediaOwnerType;
    ownerId: string;
    connectionGen: number;
    expectedInstanceId?: string;
    startSortOrder?: number;
    items: MediaUploadBytesItemDto[];
  }): Promise<MediaBatchUploadOutcomeDto> {
    return getDesktopBridge().media.uploadBytes(params);
  },
  delete(
    attachmentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
    stagedOnly = false,
  ): Promise<MediaDeleteResponseDto> {
    return getDesktopBridge().media.delete(attachmentId, connectionGen, expectedInstanceId, stagedOnly);
  },
  updateSortOrder(
    attachmentId: string,
    sortOrder: number,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MediaAttachmentDto> {
    return getDesktopBridge().media.updateSortOrder(
      attachmentId,
      sortOrder,
      connectionGen,
      expectedInstanceId,
    );
  },
  updateTranscript(
    attachmentId: string,
    transcriptText: string | null,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MediaAttachmentDto> {
    return getDesktopBridge().media.updateTranscript(
      attachmentId,
      transcriptText,
      connectionGen,
      expectedInstanceId,
    );
  },
  buildContentUrl(connectionGen: number, attachmentId: string): string {
    return `${MEDIA_PROTOCOL_SCHEME}://attachment/${connectionGen}/${encodeURIComponent(attachmentId)}`;
  },
};
