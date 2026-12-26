import React, { useEffect, useMemo, useRef, useState, type RefObject } from 'react';
import {
  ArrowLeft,
  ArrowRight,
  ClipboardPaste,
  ImagePlus,
  Mic,
  Paperclip,
  Play,
  Trash2,
} from 'lucide-react';
import type { MediaAttachmentDto, MediaOwnerType } from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import {
  buildMediaContentUrl,
  useDeleteMedia,
  useOwnerMedia,
  usePickAndUploadMedia,
  useReorderMedia,
} from './api';
import { MediaLightbox } from './MediaLightbox';
import { useMediaIntake } from './useMediaIntake';

export interface MediaStripProps {
  ownerType: MediaOwnerType;
  ownerId: string;
  editable: boolean;
  /** Optional preloaded items (skips per-card IPC query when parent batch-fetched by ownerType). */
  preloadedItems?: MediaAttachmentDto[];
  /** Visual surface palette: warm editorial paper (diary) vs neutral glass (mood). */
  variant?: 'editorial' | 'glass';
  /** Compact height for dense timeline cards. */
  compact?: boolean;
  /** Optional parent container ref for scoped Ctrl+V paste and Drag & Drop. */
  intakeScopeRef?: RefObject<HTMLElement | null>;
  /** Disable paste/drop intake temporarily (e.g. while diary session is connecting). */
  intakeDisabled?: boolean;
  /** Notify parent when files are dragged over `intakeScopeRef` to render a drop overlay. */
  onDraggingFilesChange?: (dragging: boolean) => void;
}

function formatDuration(seconds: number): string {
  if (!Number.isFinite(seconds) || seconds <= 0) return '0:00';
  const total = Math.round(seconds);
  const mins = Math.floor(total / 60);
  const secs = total % 60;
  return `${mins}:${String(secs).padStart(2, '0')}`;
}

interface CollageTileProps {
  item: MediaAttachmentDto;
  url: string;
  broken: boolean;
  durationSec?: number;
  editable: boolean;
  canMoveLeft: boolean;
  canMoveRight: boolean;
  busy: boolean;
  extraCount?: number;
  className?: string;
  onOpen: () => void;
  onBroken: () => void;
  onDuration: (seconds: number) => void;
  onMoveLeft: () => void;
  onMoveRight: () => void;
  onDelete: () => void;
}

const CollageTile: React.FC<CollageTileProps> = ({
  item,
  url,
  broken,
  durationSec,
  editable,
  canMoveLeft,
  canMoveRight,
  busy,
  extraCount = 0,
  className = '',
  onOpen,
  onBroken,
  onDuration,
  onMoveLeft,
  onMoveRight,
  onDelete,
}) => {
  return (
    <div
      className={`group relative overflow-hidden bg-[#e8e1d3] ${className}`}
    >
      <button
        type="button"
        onClick={onOpen}
        aria-label={item.media_kind === 'video' ? '播放视频' : '查看大图'}
        className="block w-full h-full cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-[#8a6734]"
      >
        {item.media_kind === 'image' && !broken ? (
          <img
            src={url}
            alt="附件图片"
            loading="lazy"
            onError={onBroken}
            className="w-full h-full object-cover transition-transform duration-500 ease-out group-hover:scale-[1.025]"
          />
        ) : item.media_kind === 'video' && !broken ? (
          <>
            <video
              src={url}
              preload="metadata"
              muted
              playsInline
              onError={onBroken}
              onLoadedMetadata={(e) => {
                if (Number.isFinite(e.currentTarget.duration)) {
                  onDuration(e.currentTarget.duration);
                }
              }}
              className="w-full h-full object-cover transition-transform duration-500 ease-out group-hover:scale-[1.025]"
            />
            {/* Subtle Apple Journal bottom gradient + duration / play pill */}
            <div className="pointer-events-none absolute inset-x-0 bottom-0 h-14 bg-gradient-to-t from-black/55 via-black/15 to-transparent" />
            <div className="pointer-events-none absolute bottom-2 right-2.5 flex items-center gap-1 text-white text-xs font-semibold tabular-nums drop-shadow-[0_1px_2px_rgba(0,0,0,0.85)]">
              {durationSec !== undefined ? (
                <span>{formatDuration(durationSec)}</span>
              ) : (
                <Play className="w-3.5 h-3.5 fill-white" />
              )}
            </div>
          </>
        ) : (
          <div className="w-full h-full flex items-center justify-center text-xs text-[#8a8072] px-3 text-center">
            {broken ? '媒体暂未就绪' : `.${item.ext}`}
          </div>
        )}

        {/* "+N" overflow indicator when >4 visual items in read/compact collage */}
        {extraCount > 0 && (
          <div className="absolute inset-0 bg-black/45 backdrop-blur-[1.5px] flex items-center justify-center text-white text-xl font-medium tracking-wide tabular-nums">
            +{extraCount}
          </div>
        )}
      </button>

      {/* Hover Floating Controls in Edit Mode (Zero bulky bottom chrome) */}
      {editable && (
        <div className="absolute top-2 right-2 z-10 flex items-center gap-0.5 rounded-full bg-black/55 backdrop-blur-md px-1.5 py-1 text-white opacity-0 group-hover:opacity-100 focus-within:opacity-100 transition-opacity">
          {canMoveLeft && (
            <button
              type="button"
              disabled={busy}
              onClick={(e) => {
                e.stopPropagation();
                onMoveLeft();
              }}
              aria-label="前移媒体"
              title="前移"
              className="p-1 rounded-full hover:bg-white/20 disabled:opacity-35 cursor-pointer"
            >
              <ArrowLeft className="w-3 h-3" />
            </button>
          )}
          {canMoveRight && (
            <button
              type="button"
              disabled={busy}
              onClick={(e) => {
                e.stopPropagation();
                onMoveRight();
              }}
              aria-label="后移媒体"
              title="后移"
              className="p-1 rounded-full hover:bg-white/20 disabled:opacity-35 cursor-pointer"
            >
              <ArrowRight className="w-3 h-3" />
            </button>
          )}
          <button
            type="button"
            disabled={busy}
            onClick={(e) => {
              e.stopPropagation();
              onDelete();
            }}
            aria-label="删除附件"
            title="删除"
            className="p-1 rounded-full hover:bg-[#c94343]/85 disabled:opacity-35 cursor-pointer"
          >
            <Trash2 className="w-3 h-3" />
          </button>
        </div>
      )}
    </div>
  );
};

export const MediaStrip: React.FC<MediaStripProps> = ({
  ownerType,
  ownerId,
  editable,
  preloadedItems,
  variant = 'editorial',
  compact = false,
  intakeScopeRef,
  intakeDisabled = false,
  onDraggingFilesChange,
}) => {
  const status = useBackendStatusStore((s) => s.status);
  const mediaRevision = useBackendStatusStore((s) => s.revisions.media);
  const useQueryFallback = preloadedItems === undefined;
  const queryResult = useOwnerMedia(ownerType, ownerId, { enabled: useQueryFallback });
  const items = preloadedItems ?? queryResult.data ?? [];
  const isLoading = useQueryFallback && queryResult.isLoading;
  const isError = useQueryFallback && queryResult.isError;
  const refetch = queryResult.refetch;
  const uploadMutation = usePickAndUploadMedia(ownerType, ownerId);
  const deleteMutation = useDeleteMedia(ownerType, ownerId);
  const reorderMutation = useReorderMedia(ownerType, ownerId);

  const stripRef = useRef<HTMLElement>(null);
  const [lightboxAttachmentId, setLightboxAttachmentId] = useState<string | null>(null);
  const [uploadNotices, setUploadNotices] = useState<string[]>([]);
  const [statusNotice, setStatusNotice] = useState<string | null>(null);
  const [brokenIds, setBrokenIds] = useState<Record<string, boolean>>({});
  const [videoDurations, setVideoDurations] = useState<Record<string, number>>({});

  // Clear transient broken-media markers when backend connection generation updates or owner changes (P2-06).
  useEffect(() => {
    setBrokenIds({});
  }, [status.connectionGen, ownerType, ownerId, mediaRevision]);

  useEffect(() => {
    if (!statusNotice) return;
    const timer = window.setTimeout(() => setStatusNotice(null), 2600);
    return () => window.clearTimeout(timer);
  }, [statusNotice]);

  const sorted = useMemo(
    () => [...items].sort((a, b) => a.sort_order - b.sort_order),
    [items],
  );
  const visualItems = useMemo(
    () => sorted.filter((x) => x.media_kind === 'image' || x.media_kind === 'video'),
    [sorted],
  );
  const audioAndFileItems = useMemo(
    () => sorted.filter((x) => x.media_kind !== 'image' && x.media_kind !== 'video'),
    [sorted],
  );

  const intake = useMediaIntake({
    ownerType,
    ownerId,
    enabled: editable,
    disabled: intakeDisabled || uploadMutation.isPending,
    scopeRef: intakeScopeRef ?? stripRef,
    getNextSortOrder: () =>
      sorted.length > 0 ? Math.max(...sorted.map((x) => x.sort_order)) + 1 : 0,
    onStatusNotice: (msg) => setStatusNotice(msg),
    onFailures: (msgs) => setUploadNotices(msgs),
  });

  useEffect(() => {
    onDraggingFilesChange?.(intake.isDraggingFiles);
  }, [intake.isDraggingFiles, onDraggingFilesChange]);

  // Per diary spec: hide completely when empty in read mode.
  if (!editable && !isLoading && !isError && sorted.length === 0) {
    return null;
  }

  const handleUpload = async () => {
    setUploadNotices([]);
    setStatusNotice(null);
    const nextSort = sorted.length > 0 ? Math.max(...sorted.map((x) => x.sort_order)) + 1 : 0;
    const outcome = await uploadMutation.mutateAsync(nextSort);
    if (!outcome.ok) {
      setUploadNotices([outcome.detail]);
      return;
    }
    if (!outcome.cancelled && outcome.failures.length > 0) {
      setUploadNotices(outcome.failures.map((f) => `${f.fileName}：${f.reason}`));
    }
  };

  const handleMoveInSorted = async (itemId: string, delta: -1 | 1) => {
    const index = sorted.findIndex((x) => x.id === itemId);
    const target = index + delta;
    if (index < 0 || target < 0 || target >= sorted.length) return;
    const next = [...sorted];
    const currentItem = next[index];
    const swapItem = next[target];
    if (!currentItem || !swapItem) return;
    next[index] = swapItem;
    next[target] = currentItem;
    await reorderMutation.mutateAsync(
      next.map((item, idx) => ({ id: item.id, sortOrder: idx })),
    );
  };

  const openLightboxFor = (itemId: string) => {
    setLightboxAttachmentId(itemId);
  };

  const renderTile = (
    item: MediaAttachmentDto,
    className: string,
    extraCount = 0,
  ) => {
    const sortedIdx = sorted.findIndex((x) => x.id === item.id);
    return (
      <CollageTile
        key={item.id}
        item={item}
        url={buildMediaContentUrl(status.connectionGen, item.id)}
        broken={Boolean(brokenIds[item.id])}
        durationSec={videoDurations[item.id]}
        editable={editable}
        canMoveLeft={sortedIdx > 0}
        canMoveRight={sortedIdx >= 0 && sortedIdx < sorted.length - 1}
        busy={reorderMutation.isPending || deleteMutation.isPending}
        extraCount={extraCount}
        className={className}
        onOpen={() => openLightboxFor(item.id)}
        onBroken={() => setBrokenIds((prev) => ({ ...prev, [item.id]: true }))}
        onDuration={(sec) => setVideoDurations((prev) => ({ ...prev, [item.id]: sec }))}
        onMoveLeft={() => void handleMoveInSorted(item.id, -1)}
        onMoveRight={() => void handleMoveInSorted(item.id, 1)}
        onDelete={() => void deleteMutation.mutateAsync(item.id)}
      />
    );
  };

  const busy = status.state !== 'ready' || uploadMutation.isPending || intake.isPending || intakeDisabled;
  const isGlass = variant === 'glass';
  const singleHeightClass = compact
    ? 'w-full aspect-[16/10] max-h-[240px] rounded-2xl'
    : 'w-full aspect-[16/10] max-h-[420px] rounded-2xl';
  const gridTwoHeightClass = compact ? 'h-[170px] sm:h-[195px]' : 'h-[260px] sm:h-[310px]';
  const gridMultiHeightClass = compact ? 'h-[185px] sm:h-[210px]' : 'h-[270px] sm:h-[320px]';

  return (
    <section
      ref={stripRef}
      aria-label="媒体附件"
      data-testid="media-strip"
      className={
        compact
          ? sorted.length > 0
            ? 'mb-3 space-y-2'
            : 'mb-2 space-y-2'
          : sorted.length > 0
            ? 'mb-6 space-y-2.5'
            : 'mb-4 space-y-2'
      }
    >
      {isError && (
        <div className="flex items-center justify-between text-xs text-[#9e4732] bg-[#f6ebe7] px-3 py-2 rounded-lg">
          <span>读取媒体失败</span>
          <button
            type="button"
            onClick={() => void refetch()}
            className="underline underline-offset-2 cursor-pointer"
          >
            重试
          </button>
        </div>
      )}

      {uploadNotices.length > 0 && (
        <div className="text-xs text-[#9e4732] bg-[#f6ebe7] px-3 py-2 rounded-lg space-y-1">
          {uploadNotices.map((msg, i) => (
            <div key={i}>{msg}</div>
          ))}
        </div>
      )}

      {/* Organic Apple Journal Visual Collage (Images & Videos, zero outer box) */}
      {visualItems.length > 0 && (
        <div className="relative">
          {visualItems.length === 1 && visualItems[0] && (
            <div className="rounded-2xl overflow-hidden shadow-[0_2px_14px_rgba(46,41,35,0.06)]">
              {renderTile(visualItems[0], singleHeightClass)}
            </div>
          )}

          {visualItems.length === 2 && visualItems[0] && visualItems[1] && (
            <div
              className={`grid grid-cols-2 gap-1.5 ${gridTwoHeightClass} rounded-2xl overflow-hidden shadow-[0_2px_14px_rgba(46,41,35,0.06)]`}
            >
              {renderTile(visualItems[0], 'h-full w-full rounded-l-2xl rounded-r-md')}
              {renderTile(visualItems[1], 'h-full w-full rounded-r-2xl rounded-l-md')}
            </div>
          )}

          {visualItems.length === 3 && visualItems[0] && visualItems[1] && visualItems[2] && (
            <div
              className={`grid grid-cols-12 gap-1.5 ${gridMultiHeightClass} rounded-2xl overflow-hidden shadow-[0_2px_14px_rgba(46,41,35,0.06)]`}
            >
              {renderTile(visualItems[0], 'col-span-7 h-full rounded-l-2xl rounded-r-md')}
              <div className="col-span-5 grid grid-rows-2 gap-1.5 h-full min-h-0">
                {renderTile(visualItems[1], 'h-full w-full rounded-tr-2xl rounded-tl-md rounded-b-md')}
                {renderTile(visualItems[2], 'h-full w-full rounded-br-2xl rounded-bl-md rounded-t-md')}
              </div>
            </div>
          )}

          {visualItems.length >= 4 &&
            visualItems[0] &&
            visualItems[1] &&
            visualItems[2] &&
            visualItems[3] && (
              <div
                className={`grid grid-cols-12 gap-1.5 ${gridMultiHeightClass} rounded-2xl overflow-hidden shadow-[0_2px_14px_rgba(46,41,35,0.06)]`}
              >
                {/* Left Hero (matches Apple Journal 4-up bento) */}
                {renderTile(visualItems[0], 'col-span-6 h-full rounded-l-2xl rounded-r-md')}
                {/* Center 2 Stacked Tiles */}
                <div className="col-span-3 grid grid-rows-2 gap-1.5 h-full min-h-0">
                  {renderTile(visualItems[1], 'h-full w-full rounded-md')}
                  {renderTile(visualItems[2], 'h-full w-full rounded-md')}
                </div>
                {/* Right Full-Height Portrait Tile */}
                {renderTile(
                  visualItems[3],
                  'col-span-3 h-full rounded-r-2xl rounded-l-md',
                  !editable && visualItems.length > 4 ? visualItems.length - 4 : 0,
                )}
              </div>
            )}

          {/* Extra items (>4) rendered as a compact manageable row in edit mode */}
          {editable && visualItems.length > 4 && (
            <div className="mt-1.5 grid grid-cols-4 sm:grid-cols-5 gap-1.5">
              {visualItems.slice(4).map((item) =>
                renderTile(item, 'aspect-square rounded-xl'),
              )}
            </div>
          )}

          {/* Subtle action pills below collage in edit mode */}
          {editable && (
            <div className="mt-2 flex flex-wrap items-center justify-end gap-1.5">
              <button
                type="button"
                disabled={busy}
                onClick={() => void intake.pasteFromClipboard()}
                title="从剪贴板粘贴图片或媒体文件 (Ctrl+V)"
                className={
                  isGlass
                    ? 'inline-flex items-center gap-1.5 text-xs px-3 py-1 rounded-full bg-black/5 hover:bg-black/10 text-current transition-colors cursor-pointer disabled:opacity-50'
                    : 'inline-flex items-center gap-1.5 text-xs px-3 py-1 rounded-full bg-[#ebe4d5]/80 hover:bg-[#e2d9c5] text-[#665640] transition-colors cursor-pointer disabled:opacity-50'
                }
              >
                <ClipboardPaste className="w-3.5 h-3.5" />
                <span>{intake.isPending ? '粘贴中…' : '粘贴剪贴板'}</span>
              </button>
              <button
                type="button"
                disabled={busy}
                onClick={() => void handleUpload()}
                className={
                  isGlass
                    ? 'inline-flex items-center gap-1.5 text-xs px-3 py-1 rounded-full bg-black/5 hover:bg-black/10 text-current transition-colors cursor-pointer disabled:opacity-50'
                    : 'inline-flex items-center gap-1.5 text-xs px-3 py-1 rounded-full bg-[#ebe4d5]/80 hover:bg-[#e2d9c5] text-[#665640] transition-colors cursor-pointer disabled:opacity-50'
                }
              >
                <ImagePlus className="w-3.5 h-3.5" />
                <span>{uploadMutation.isPending ? '上传中…' : '继续添加媒体'}</span>
              </button>
            </div>
          )}
        </div>
      )}

      {/* Subtle Voice Memo / File Rows (below photo collage, borderless warm surface) */}
      {audioAndFileItems.length > 0 && (
        <div className="space-y-2">
          {audioAndFileItems.map((item) => {
            const url = buildMediaContentUrl(status.connectionGen, item.id);
            return (
              <div
                key={item.id}
                className={
                  isGlass
                    ? 'group flex flex-col gap-2 rounded-2xl bg-black/[0.04] px-3.5 py-2.5'
                    : 'group flex flex-col gap-2 rounded-2xl bg-[#ece6d8]/75 px-3.5 py-2.5'
                }
              >
                <div className="flex items-center gap-2.5">
                  <span
                    className={
                      isGlass
                        ? 'w-7 h-7 rounded-full bg-black/10 text-current flex items-center justify-center shrink-0'
                        : 'w-7 h-7 rounded-full bg-[#dfd6c3] text-[#7a5d32] flex items-center justify-center shrink-0'
                    }
                  >
                    {item.media_kind === 'audio' ? (
                      <Mic className="w-3.5 h-3.5" />
                    ) : (
                      <Paperclip className="w-3.5 h-3.5" />
                    )}
                  </span>
                  {item.media_kind === 'audio' ? (
                    <audio src={url} controls className="h-8 flex-1 min-w-0" />
                  ) : (
                    <button
                      type="button"
                      onClick={() => openLightboxFor(item.id)}
                      className="text-xs text-[#4a4238] hover:underline truncate cursor-pointer flex-1 text-left"
                    >
                      附件 .{item.ext}
                    </button>
                  )}
                  {editable && (
                    <button
                      type="button"
                      disabled={deleteMutation.isPending}
                      onClick={() => void deleteMutation.mutateAsync(item.id)}
                      aria-label="删除附件"
                      className="p-1.5 rounded-full text-[#8a8072] hover:text-[#9e4732] hover:bg-[#e1d8c6] transition-colors cursor-pointer"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  )}
                </div>
                {item.transcript_text && (
                  <p className="text-xs text-[#5d5448] leading-relaxed pl-9 whitespace-pre-wrap">
                    {item.transcript_text}
                  </p>
                )}
              </div>
            );
          })}
        </div>
      )}

      {/* Minimal Ghost Trigger in Edit Mode when No Media Yet (zero bulky box!) */}
      {editable && !isLoading && visualItems.length === 0 && (
        <div className="flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            disabled={busy}
            onClick={() => void handleUpload()}
            className={
              isGlass
                ? 'inline-flex items-center gap-1.5 text-xs px-3 py-1.5 rounded-full text-current opacity-65 hover:opacity-100 hover:bg-black/5 transition-all cursor-pointer disabled:opacity-35'
                : 'inline-flex items-center gap-1.5 text-xs px-3 py-1.5 rounded-full text-[#7c6d58] hover:text-[#3b3328] hover:bg-[#ebe4d5]/85 transition-colors cursor-pointer disabled:opacity-50'
            }
          >
            <ImagePlus className={isGlass ? 'w-3.5 h-3.5' : 'w-3.5 h-3.5 text-[#9a7742]'} />
            <span>{uploadMutation.isPending ? '上传中…' : '添加照片、视频或录音'}</span>
          </button>
          <button
            type="button"
            disabled={busy}
            onClick={() => void intake.pasteFromClipboard()}
            title="从剪贴板粘贴图片或媒体文件 (Ctrl+V)"
            className={
              isGlass
                ? 'inline-flex items-center gap-1.5 text-xs px-3 py-1.5 rounded-full text-current opacity-65 hover:opacity-100 hover:bg-black/5 transition-all cursor-pointer disabled:opacity-35'
                : 'inline-flex items-center gap-1.5 text-xs px-3 py-1.5 rounded-full text-[#7c6d58] hover:text-[#3b3328] hover:bg-[#ebe4d5]/85 transition-colors cursor-pointer disabled:opacity-50'
            }
          >
            <ClipboardPaste className={isGlass ? 'w-3.5 h-3.5' : 'w-3.5 h-3.5 text-[#9a7742]'} />
            <span>{intake.isPending ? '粘贴中…' : '粘贴剪贴板'}</span>
          </button>
        </div>
      )}

      {statusNotice && (
        <div
          role="status"
          aria-live="polite"
          className="pointer-events-none fixed bottom-6 left-1/2 -translate-x-1/2 z-50 rounded-full bg-[#2E2923]/90 text-[#FAF8F3] text-xs px-4 py-2 shadow-lg backdrop-blur-md"
        >
          {statusNotice}
        </div>
      )}

      <MediaLightbox
        attachments={sorted}
        activeAttachmentId={lightboxAttachmentId}
        connectionGen={status.connectionGen}
        onSelectAttachmentId={(id) => setLightboxAttachmentId(id)}
        onClose={() => setLightboxAttachmentId(null)}
      />
    </section>
  );
};
