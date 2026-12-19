import React from 'react';
import { ImagePlus } from 'lucide-react';

export interface MediaDropOverlayProps {
  visible: boolean;
  variant?: 'editorial' | 'glass' | 'records';
}

export const MediaDropOverlay: React.FC<MediaDropOverlayProps> = ({
  visible,
  variant = 'editorial',
}) => {
  if (!visible) return null;

  const surfaceClass =
    variant === 'glass'
      ? 'bg-white/75 border-stone-400/70 text-stone-700'
      : variant === 'records'
        ? 'bg-[#fffefa]/90 border-[#b26c5c]/70 text-[#5d332a]'
        : 'bg-[#F5F2EA]/85 border-[#9A7742]/70 text-[#5E4725]';

  return (
    <div
      aria-hidden="true"
      data-testid="media-drop-overlay"
      className={`pointer-events-none absolute inset-2 z-30 flex flex-col items-center justify-center gap-2 rounded-2xl border-2 border-dashed backdrop-blur-[2px] transition-opacity ${surfaceClass}`}
    >
      <div className="flex items-center gap-2 rounded-full bg-white/85 px-4 py-2 text-sm font-medium shadow-sm">
        <ImagePlus className="w-4 h-4" />
        <span>松开以添加媒体附件</span>
      </div>
      <span className="text-xs opacity-75">支持图片、视频与音频</span>
    </div>
  );
};
