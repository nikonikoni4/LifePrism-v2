import React, { useState } from 'react';
import {
  getTodayLocalDateKey,
  type PageComponentProps,
  type TargetId,
} from '@renderer/shared/navigation';

interface PillarItem {
  id: string;
  title: string;
  metaphor: string;
  description: string;
  targetId: TargetId;
  ready: boolean;
}

const PILLARS: readonly PillarItem[] = [
  {
    id: 'mood',
    title: '心情',
    metaphor: 'CLOUDS',
    description: '如云漂浮，接纳情绪，不加评判。',
    targetId: 'mindspace.mood',
    ready: true,
  },
  {
    id: 'diary',
    title: '日记',
    metaphor: 'STREAM',
    description: '叶随流水，记录当下，自然流淌。',
    targetId: 'diary.day',
    ready: true,
  },
  {
    id: 'value',
    title: '价值',
    metaphor: 'COMPASS',
    description: '追寻内心指南针，确定生命航向。',
    targetId: 'mindspace.values',
    ready: false,
  },
  {
    id: 'commitment',
    title: '承诺',
    metaphor: 'PATH',
    description: '言出必行，脚踏实地，坚定践行。',
    targetId: 'mindspace.commitments',
    ready: false,
  },
];

export const MindSpaceEntryPage: React.FC<PageComponentProps<'mindspace.entry'>> = ({ nav }) => {
  const [hoveredId, setHoveredId] = useState<string | null>(null);

  const handleOpenPillar = (pillar: PillarItem) => {
    if (pillar.targetId === 'diary.day') {
      nav.pushTarget({
        targetId: 'diary.day',
        params: { date: getTodayLocalDateKey() },
      });
      return;
    }
    if (
      pillar.targetId === 'mindspace.mood' ||
      pillar.targetId === 'mindspace.values' ||
      pillar.targetId === 'mindspace.commitments'
    ) {
      nav.pushTarget({ targetId: pillar.targetId, params: {} });
    }
  };

  return (
    <div
      data-testid="mindspace-entry"
      className="lp-theme-zen relative w-full h-full overflow-hidden select-none flex flex-col items-center justify-center"
    >
      {/* Scoped Rice-Paper Gradient & Subtle Ambient Ink Blobs */}
      <div className="absolute inset-0 z-0 pointer-events-none overflow-hidden">
        <div className="absolute inset-0 bg-gradient-to-b from-[#f5f5f2] via-[#f0f0eb] to-[#e6e6e1]" />
        <div
          className="lp-zen-blob absolute rounded-full blur-3xl"
          style={{ width: 460, height: 460, left: '12%', top: '8%' }}
        />
        <div
          className="lp-zen-blob absolute rounded-full blur-3xl"
          style={{ width: 540, height: 540, right: '6%', bottom: '6%', animationDelay: '-11s' }}
        />
      </div>

      {/* Top-left Quiet Branding */}
      <div className="absolute top-8 left-8 md:top-11 md:left-12 z-20 flex flex-col items-start gap-2 pointer-events-none">
        <div className="w-11 h-11 border border-[#444444]/80 rounded-full flex items-center justify-center">
          <span className="font-editorial text-lg italic text-[#222222]">M</span>
        </div>
        <span className="text-[11px] tracking-[0.28em] text-[#555550] uppercase">Mind Space</span>
      </div>

      {/* Four Vertical Calligraphic Pillars (心情 / 日记 / 价值 / 承诺) */}
      <nav
        aria-label="心灵空间入口"
        className="relative z-10 flex flex-row items-center justify-center w-full max-w-4xl px-6 overflow-x-auto"
      >
        <div className="flex flex-row items-center border-l border-black/10">
          {PILLARS.map((pillar) => {
            const isHovered = hoveredId === pillar.id;
            const isDimmed = hoveredId !== null && !isHovered;

            return (
              <button
                key={pillar.id}
                type="button"
                data-testid={`mindspace-pillar-${pillar.id}`}
                onMouseEnter={() => setHoveredId(pillar.id)}
                onMouseLeave={() => setHoveredId((prev) => (prev === pillar.id ? null : prev))}
                onFocus={() => setHoveredId(pillar.id)}
                onBlur={() => setHoveredId((prev) => (prev === pillar.id ? null : prev))}
                onClick={() => handleOpenPillar(pillar)}
                style={{
                  opacity: isDimmed ? 0.42 : 1,
                }}
                className="relative h-[64vh] min-h-[380px] max-h-[560px] w-36 sm:w-44 md:w-48 flex flex-col items-center justify-center border-r border-black/10 bg-transparent hover:bg-black/[0.025] transition-all duration-300 cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-[#a63737]"
              >
                {/* Upper: Metaphor & Vertical Title */}
                <div
                  className="flex flex-col items-center gap-6 transition-transform duration-300"
                  style={{ transform: isHovered ? 'translateY(-56px)' : 'translateY(0)' }}
                >
                  <span className="text-[10px] tracking-[0.3em] uppercase text-[#666660]">
                    {pillar.metaphor}
                  </span>
                  <div className="flex flex-col items-center gap-3">
                    {pillar.title.split('').map((ch, idx) => (
                      <span
                        key={idx}
                        className="font-editorial text-3xl md:text-4xl transition-all duration-300"
                        style={{
                          color: isHovered ? '#111111' : '#262624',
                          transform: isHovered ? 'scale(1.06)' : 'scale(1)',
                        }}
                      >
                        {ch}
                      </span>
                    ))}
                  </div>
                </div>

                {/* Middle: Vertical Description Revealed on Hover/Focus */}
                <div
                  className="absolute top-[54%] w-full flex flex-col items-center pointer-events-none transition-all duration-300"
                  style={{
                    opacity: isHovered ? 1 : 0,
                    transform: isHovered ? 'translateY(0)' : 'translateY(14px)',
                  }}
                >
                  <div className="w-px h-5 bg-gradient-to-b from-black/25 to-transparent mb-3" />
                  <div className="writing-vertical-rl font-editorial text-xs text-[#444440] tracking-[0.22em] leading-relaxed h-28 flex items-center">
                    {pillar.description}
                  </div>
                </div>

                {/* Bottom: Red Seal Stamp (fixed horizontal alignment across all 4 pillars) */}
                <div
                  className="absolute bottom-11 flex flex-col items-center transition-transform duration-300"
                  style={{ transform: isHovered ? 'translateY(14px)' : 'translateY(0)' }}
                >
                  <div
                    className="w-8 h-8 border rounded-sm flex items-center justify-center transition-all duration-300"
                    style={{
                      borderColor: isHovered ? '#c94343' : '#a63737',
                      transform: isHovered ? 'rotate(0deg)' : 'rotate(45deg)',
                      opacity: pillar.ready ? 0.85 : 0.45,
                    }}
                  >
                    <div
                      className="w-3.5 h-3.5 rounded-full transition-colors duration-300"
                      style={{
                        backgroundColor: isHovered ? '#c94343' : '#a63737',
                      }}
                    />
                  </div>
                  <span
                    className="mt-2.5 h-4 text-[10px] tracking-[0.16em] text-[#888882] whitespace-nowrap"
                    aria-hidden={pillar.ready}
                  >
                    {pillar.ready ? '' : '待接入'}
                  </span>
                </div>
              </button>
            );
          })}
        </div>
      </nav>

      {/* Footer Poem */}
      <div className="absolute bottom-7 left-1/2 -translate-x-1/2 z-20 pointer-events-none">
        <span className="font-editorial text-xs tracking-[0.4em] text-[#555550]/85 whitespace-nowrap">
          行到水穷处，坐看云起时
        </span>
      </div>
    </div>
  );
};

export default MindSpaceEntryPage;
