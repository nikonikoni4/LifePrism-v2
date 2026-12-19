import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import type { MediaAttachmentDto, MediaOwnerType } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { useUploadClipboardMedia, useUploadMediaBytes } from './api';
import {
  decideClipboardPaste,
  formatMediaAddedNotice,
  hasDraggedFiles,
  isEventInActiveMediaScope,
  isTextEditableElement,
  readFilesForMediaUpload,
} from './clipboardUtils';

export interface UseMediaIntakeOptions {
  ownerType: MediaOwnerType;
  ownerId: string;
  enabled: boolean;
  getNextSortOrder: () => number;
  scopeRef?: RefObject<HTMLElement | null>;
  disabled?: boolean;
  onUploaded?: (items: MediaAttachmentDto[], source: 'clipboard' | 'drop') => void;
  onStatusNotice?: (message: string) => void;
  onFailures?: (messages: string[]) => void;
}

export interface UseMediaIntakeResult {
  isPending: boolean;
  isDraggingFiles: boolean;
  pasteFromClipboard: () => Promise<void>;
  uploadFiles: (files: readonly File[], source: 'clipboard' | 'drop') => Promise<void>;
}

export function useMediaIntake({
  ownerType,
  ownerId,
  enabled,
  getNextSortOrder,
  scopeRef,
  disabled = false,
  onUploaded,
  onStatusNotice,
  onFailures,
}: UseMediaIntakeOptions): UseMediaIntakeResult {
  const status = useBackendStatusStore((s) => s.status);
  const clipboardMutation = useUploadClipboardMedia(ownerType, ownerId);
  const bytesMutation = useUploadMediaBytes(ownerType, ownerId);
  const [readingFiles, setReadingFiles] = useState(false);
  const [isDraggingFiles, setIsDraggingFiles] = useState(false);

  const inFlightRef = useRef(false);
  const dragDepthRef = useRef(0);
  const getNextSortOrderRef = useRef(getNextSortOrder);
  const onUploadedRef = useRef(onUploaded);
  const onStatusNoticeRef = useRef(onStatusNotice);
  const onFailuresRef = useRef(onFailures);
  const uploadClipboardAsync = clipboardMutation.mutateAsync;
  const uploadBytesAsync = bytesMutation.mutateAsync;

  useEffect(() => {
    getNextSortOrderRef.current = getNextSortOrder;
    onUploadedRef.current = onUploaded;
    onStatusNoticeRef.current = onStatusNotice;
    onFailuresRef.current = onFailures;
  }, [getNextSortOrder, onUploaded, onStatusNotice, onFailures]);

  const isReady = status.state === 'ready';
  const isPending = readingFiles || clipboardMutation.isPending || bytesMutation.isPending;
  const activeEnabled = enabled && isReady && !disabled;

  const pasteFromClipboard = useCallback(async () => {
    if (!activeEnabled || inFlightRef.current) return;
    inFlightRef.current = true;
    onFailuresRef.current?.([]);
    try {
      const outcome = await uploadClipboardAsync(getNextSortOrderRef.current());
      if (!outcome.ok) {
        onFailuresRef.current?.([outcome.detail]);
        return;
      }
      if (outcome.empty) {
        onStatusNoticeRef.current?.('剪贴板中没有可导入的图片或媒体文件');
        return;
      }
      if (outcome.items.length > 0) {
        onUploadedRef.current?.(outcome.items, 'clipboard');
        onStatusNoticeRef.current?.(formatMediaAddedNotice(outcome.items, 'clipboard'));
      }
      if (outcome.failures.length > 0) {
        onFailuresRef.current?.(outcome.failures.map((f) => `${f.fileName}：${f.reason}`));
      }
    } catch (err) {
      onFailuresRef.current?.([err instanceof Error ? err.message : '从剪贴板导入失败，请稍后重试']);
    } finally {
      inFlightRef.current = false;
    }
  }, [activeEnabled, uploadClipboardAsync]);

  const uploadFiles = useCallback(
    async (files: readonly File[], source: 'clipboard' | 'drop') => {
      if (!activeEnabled || inFlightRef.current || files.length === 0) return;
      inFlightRef.current = true;
      setReadingFiles(true);
      onFailuresRef.current?.([]);
      try {
        const prepared = await readFilesForMediaUpload(files, source);
        setReadingFiles(false);

        // If the user Ctrl+V'd a single large video/audio file copied in Explorer (>50MB),
        // let main process stream it directly from OS clipboard (text/uri-list) up to 200MB.
        if (prepared.validItems.length === 0 && prepared.oversizedSingleAvCandidate) {
          const fallback = await uploadClipboardAsync(getNextSortOrderRef.current());
          if (fallback.ok && !fallback.empty) {
            if (fallback.items.length > 0) {
              onUploadedRef.current?.(fallback.items, 'clipboard');
              onStatusNoticeRef.current?.(formatMediaAddedNotice(fallback.items, 'clipboard'));
            }
            if (fallback.failures.length > 0) {
              onFailuresRef.current?.(fallback.failures.map((f) => `${f.fileName}：${f.reason}`));
            }
            return;
          }
        }

        const mergedFailures = [...prepared.preFailures];
        if (prepared.validItems.length > 0) {
          const outcome = await uploadBytesAsync({
            startSortOrder: getNextSortOrderRef.current(),
            items: prepared.validItems,
          });
          if (!outcome.ok) {
            onFailuresRef.current?.([
              ...mergedFailures.map((f) => `${f.fileName}：${f.reason}`),
              outcome.detail,
            ]);
            return;
          }
          if (!outcome.empty) {
            if (outcome.items.length > 0) {
              onUploadedRef.current?.(outcome.items, source);
              onStatusNoticeRef.current?.(formatMediaAddedNotice(outcome.items, source));
            }
            mergedFailures.push(...outcome.failures);
          }
        }

        if (mergedFailures.length > 0) {
          onFailuresRef.current?.(mergedFailures.map((f) => `${f.fileName}：${f.reason}`));
        }
      } catch (err) {
        onFailuresRef.current?.([err instanceof Error ? err.message : '导入媒体失败，请稍后重试']);
      } finally {
        setReadingFiles(false);
        inFlightRef.current = false;
      }
    },
    [activeEnabled, uploadBytesAsync, uploadClipboardAsync],
  );

  const uploadFilesRef = useRef(uploadFiles);
  useEffect(() => {
    uploadFilesRef.current = uploadFiles;
  }, [uploadFiles]);

  // Scoped Ctrl+V listener
  useEffect(() => {
    if (!activeEnabled) return;
    const handlePaste = (event: ClipboardEvent) => {
      if (inFlightRef.current) return;
      const scopeEl = scopeRef?.current ?? null;
      if (!isEventInActiveMediaScope(event.target, scopeEl)) return;
      const targetEl =
        (event.target instanceof Element ? event.target : null) ?? document.activeElement;
      const decision = decideClipboardPaste(event.clipboardData, isTextEditableElement(targetEl));
      if (decision.action === 'ignore') return;
      event.preventDefault();
      void uploadFilesRef.current(decision.files, 'clipboard');
    };
    window.addEventListener('paste', handlePaste);
    return () => window.removeEventListener('paste', handlePaste);
  }, [activeEnabled, scopeRef]);

  // Scoped Drag & Drop listener on scopeRef
  useEffect(() => {
    const scopeEl = scopeRef?.current;
    if (!activeEnabled || !scopeEl) {
      dragDepthRef.current = 0;
      setIsDraggingFiles(false);
      return;
    }

    const handleDragEnter = (event: DragEvent) => {
      if (!hasDraggedFiles(event.dataTransfer)) return;
      event.preventDefault();
      dragDepthRef.current += 1;
      setIsDraggingFiles(true);
    };

    const handleDragOver = (event: DragEvent) => {
      if (!hasDraggedFiles(event.dataTransfer)) return;
      event.preventDefault();
      if (event.dataTransfer) {
        event.dataTransfer.dropEffect = 'copy';
      }
      setIsDraggingFiles(true);
    };

    const handleDragLeave = (event: DragEvent) => {
      if (!hasDraggedFiles(event.dataTransfer)) return;
      dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
      if (dragDepthRef.current === 0) {
        setIsDraggingFiles(false);
      }
    };

    const handleDrop = (event: DragEvent) => {
      if (!hasDraggedFiles(event.dataTransfer)) return;
      event.preventDefault();
      event.stopPropagation();
      dragDepthRef.current = 0;
      setIsDraggingFiles(false);
      const dropped = Array.from(event.dataTransfer?.files ?? []);
      if (dropped.length > 0) {
        void uploadFilesRef.current(dropped, 'drop');
      }
    };

    const handleDragEnd = () => {
      dragDepthRef.current = 0;
      setIsDraggingFiles(false);
    };

    scopeEl.addEventListener('dragenter', handleDragEnter);
    scopeEl.addEventListener('dragover', handleDragOver);
    scopeEl.addEventListener('dragleave', handleDragLeave);
    scopeEl.addEventListener('drop', handleDrop);
    window.addEventListener('dragend', handleDragEnd);
    return () => {
      scopeEl.removeEventListener('dragenter', handleDragEnter);
      scopeEl.removeEventListener('dragover', handleDragOver);
      scopeEl.removeEventListener('dragleave', handleDragLeave);
      scopeEl.removeEventListener('drop', handleDrop);
      window.removeEventListener('dragend', handleDragEnd);
      dragDepthRef.current = 0;
      setIsDraggingFiles(false);
    };
  }, [activeEnabled, scopeRef]);

  return {
    isPending,
    isDraggingFiles,
    pasteFromClipboard,
    uploadFiles,
  };
}
