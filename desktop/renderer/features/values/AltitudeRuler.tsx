import type { CoreValue, ValueScenario } from './types';
import type { DepthLayer } from './spatialEngine';

interface AltitudeRulerProps {
  depth: DepthLayer;
  activeValue: CoreValue | null;
  activeScenario: ValueScenario | null;
  onZoomToL1: () => void;
  onZoomToL2: () => void;
}

export function AltitudeRuler({
  depth,
  activeValue,
  activeScenario,
  onZoomToL1,
  onZoomToL2,
}: AltitudeRulerProps) {
  const accent = activeValue?.accent ?? '#1C1917';

  return (
    <div
      className="pointer-events-none absolute inset-x-0 bottom-5 md:bottom-8 z-30 flex items-end justify-between px-6 md:px-10"
      aria-label="空间层级标尺"
    >
      <div className="pointer-events-auto flex items-center gap-3 md:gap-4 text-xs tracking-[0.14em] text-[#78716C]">
        <button
          type="button"
          onClick={onZoomToL1}
          aria-current={depth === 'l1' ? 'step' : undefined}
          className={`inline-flex items-center gap-2 py-2 whitespace-nowrap shrink-0 transition-colors duration-200 cursor-pointer ${
            depth === 'l1'
              ? 'text-[#1C1917] font-medium'
              : 'text-[#78716C] hover:text-[#1C1917]'
          }`}
        >
          <span
            aria-hidden="true"
            className="inline-block w-1.5 h-1.5 rounded-full transition-transform duration-300"
            style={{
              backgroundColor: depth === 'l1' ? '#1C1917' : 'rgba(120, 113, 108, 0.35)',
              transform: depth === 'l1' ? 'scale(1.15)' : 'scale(0.85)',
            }}
          />
          <span className="text-[11px] tracking-[0.18em]">L1</span>
          <span>价值原野</span>
        </button>

        <span
          aria-hidden="true"
          className="h-px transition-all duration-300"
          style={{
            width: activeValue ? '24px' : '12px',
            backgroundColor: activeValue ? accent : 'rgba(120, 113, 108, 0.25)',
            opacity: activeValue ? 0.55 : 0.4,
          }}
        />

        <button
          type="button"
          disabled={!activeValue}
          onClick={onZoomToL2}
          aria-current={depth === 'l2' ? 'step' : undefined}
          className={`inline-flex items-center gap-2 py-2 whitespace-nowrap shrink-0 transition-colors duration-200 ${
            !activeValue
              ? 'text-[#A8A29E] cursor-default'
              : depth === 'l2'
                ? 'font-medium cursor-pointer'
                : 'text-[#78716C] hover:text-[#1C1917] cursor-pointer'
          }`}
          style={{
            color: depth === 'l2' && activeValue ? accent : undefined,
          }}
        >
          <span className="text-[11px] tracking-[0.18em]">L2</span>
          <span>{activeValue ? activeValue.keyword : '情景场'}</span>
        </button>

        {activeScenario && (
          <>
            <span
              aria-hidden="true"
              className="w-4 h-px"
              style={{ backgroundColor: accent, opacity: 0.45 }}
            />
            <span
              className="inline-flex items-center gap-1.5 py-2 font-medium whitespace-nowrap shrink-0"
              style={{ color: accent }}
            >
              <span>凝视</span>
            </span>
          </>
        )}
      </div>

      <p className="hidden md:block text-[11px] tracking-[0.14em] text-[#8C857B] select-none whitespace-nowrap">
        {depth === 'l1'
          ? '点选价值词潜入情景 · 滚轮缩放 · 拖拽漫游'
          : depth === 'l2'
            ? '点选情景深入凝视 · 滚轮退远 · 左右键切换价值'
            : '点选空白处或按 ESC 返回情景场 · 左右键切换情景'}
      </p>
    </div>
  );
}
