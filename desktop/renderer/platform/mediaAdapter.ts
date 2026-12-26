import { MEDIA_PROTOCOL_SCHEME } from '@bridge/channels';
import type {
  MediaAttachmentDto,
  MediaBatchUploadOutcomeDto,
  MediaDeleteResponseDto,
  MediaOwnerType,
  MediaPickUploadOutcomeDto,
  MediaUploadBytesItemDto,
} from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const mediaAdapter = {
  list(params: {
    ownerType: MediaOwnerType;
    ownerId?: string;
    ownerIds?: string[];
    includeDeleted?: boolean;
  }): Promise<MediaAttachmentDto[]> {
    return getDesktopBridge().media.list(params);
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
