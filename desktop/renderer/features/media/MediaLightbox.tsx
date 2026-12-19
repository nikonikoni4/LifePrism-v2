import React, { useEffect, useRef } from 'react';
import { ChevronLeft, ChevronRight, X } from 'lucide-react';
import type { MediaAttachmentDto } from '@bridge/types';
import { buildMediaContentUrl } from './api';

interface MediaLightboxProps {
  attachments: readonly MediaAttachmentDto[];
  activeAttachmentId: string | null;
  connectionGen: number;
  onSelectAttachmentId: (nextId: string) => void;
  onClose: () => void;
}

export const MediaLightbox: React.FC<MediaLightboxProps> = ({
  attachments,
  activeAttachmentId,
  connectionGen,
  onSelectAttachmentId,
  onClose,
}) => {
  const mediaElRef = useRef<HTMLMediaElement | null>(null);
  const activeIndex =
    activeAttachmentId !== null
      ? attachments.findIndex((item) => item.id === activeAttachmentId)
      : -1;
  const attachment = activeIndex >= 0 ? (attachments[activeIndex] ?? null) : null;
  const total = attachments.length;
  const hasPrev = activeIndex > 0;
  const hasNext = activeIndex >= 0 && activeIndex < total - 1;

  // Pause active video/audio immediately when window hides to tray or lightbox closes/switches (P2-06).
  useEffect(() => {
    const pauseMedia = () => {
      const el = mediaElRef.current;
      if (el && !el.paused) {
        el.pause();
      }
    };
    const onVisibilityChange = () => {
      if (document.visibilityState === 'hidden') {
        pauseMedia();
      }
    };
    document.addEventListener('visibilitychange', onVisibilityChange);
    return () => {
      document.removeEventListener('visibilitychange', onVisibilityChange);
      pauseMedia();
    };
  }, [activeAttachmentId]);

  useEffect(() => {
    if (!attachment) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        onClose();
      } else if (e.key === 'ArrowLeft' && hasPrev) {
        e.preventDefault();
        const prevItem = attachments[activeIndex - 1];
        if (prevItem) onSelectAttachmentId(prevItem.id);
      } else if (e.key === 'ArrowRight' && hasNext) {
        e.preventDefault();
        const nextItem = attachments[activeIndex + 1];
        if (nextItem) onSelectAttachmentId(nextItem.id);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [activeIndex, attachment, attachments, hasNext, hasPrev, onClose, onSelectAttachmentId]);

  if (!attachment) return null;

  const src = buildMediaContentUrl(connectionGen, attachment.id);
  const sizeKb = Math.max(1, Math.round(attachment.size_bytes / 1024));

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label="媒体预览"
      data-media-paste-ignore="true"
      className="fixed inset-0 z-50 flex items-center justify-center bg-[#14110e]/85 backdrop-blur-sm p-4 sm:p-8"
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      {/* Top Floating Bar */}
      <div className="fixed top-4 left-6 right-6 flex items-center justify-between text-xs text-white/80 pointer-events-none">
        <span className="pointer-events-auto px-3 py-1.5 rounded-full bg-black/45 backdrop-blur-md tabular-nums">
          {total > 1 ? `${activeIndex + 1} / ${total} · ` : ''}
          .{attachment.ext} · {sizeKb} KB
        </span>
        <button
          type="button"
          onClick={onClose}
          aria-label="关闭媒体预览"
          className="pointer-events-auto p-2 rounded-full bg-black/45 hover:bg-black/70 text-white transition-colors cursor-pointer"
        >
          <X className="w-4 h-4" />
        </button>
      </div>

      {/* Previous / Next Gallery Controls */}
      {hasPrev && (
        <button
          type="button"
          onClick={() => {
            const prevItem = attachments[activeIndex - 1];
            if (prevItem) onSelectAttachmentId(prevItem.id);
          }}
          aria-label="上一项媒体"
          className="fixed left-4 sm:left-7 top-1/2 -translate-y-1/2 p-2.5 rounded-full bg-black/45 hover:bg-black/70 text-white transition-colors cursor-pointer"
        >
          <ChevronLeft className="w-5 h-5" />
        </button>
      )}
      {hasNext && (
        <button
          type="button"
          onClick={() => {
            const nextItem = attachments[activeIndex + 1];
            if (nextItem) onSelectAttachmentId(nextItem.id);
          }}
          aria-label="下一项媒体"
          className="fixed right-4 sm:right-7 top-1/2 -translate-y-1/2 p-2.5 rounded-full bg-black/45 hover:bg-black/70 text-white transition-colors cursor-pointer"
        >
          <ChevronRight className="w-5 h-5" />
        </button>
      )}

      {/* Main Media Stage */}
      <div className="relative max-w-5xl max-h-[84vh] flex items-center justify-center">
        {attachment.media_kind === 'image' ? (
          <img
            src={src}
            alt="日记图片"
            className="max-w-full max-h-[84vh] object-contain rounded-xl shadow-2xl"
          />
        ) : attachment.media_kind === 'video' ? (
          <video
            key={attachment.id}
            ref={(el) => {
              mediaElRef.current = el;
            }}
            src={src}
            controls
            autoPlay
            preload="metadata"
            className="max-w-full max-h-[84vh] rounded-xl bg-black shadow-2xl"
          />
        ) : attachment.media_kind === 'audio' ? (
          <div className="w-[min(90vw,28rem)] space-y-4 bg-[#faf8f3] p-6 rounded-2xl border border-[#e2dac9] shadow-2xl">
            <audio
              key={attachment.id}
              ref={(el) => {
                mediaElRef.current = el;
              }}
              src={src}
              controls
              className="w-full"
            />
            {attachment.transcript_text && (
              <div className="text-xs text-[#4a4238] leading-relaxed border-t border-[#e4dccb] pt-3">
                <div className="text-[11px] text-[#6d6458] mb-1">语音转写文本</div>
                <p className="whitespace-pre-wrap">{attachment.transcript_text}</p>
              </div>
            )}
          </div>
        ) : (
          <div className="px-6 py-4 rounded-xl bg-[#faf8f3] text-xs text-[#665d53]">
            暂不支持直接内联预览此文件格式
          </div>
        )}
      </div>
    </div>
  );
};
