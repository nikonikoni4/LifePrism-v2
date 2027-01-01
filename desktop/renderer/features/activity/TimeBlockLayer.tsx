import React, { useCallback, useRef, useState } from 'react';
import { Plus } from 'lucide-react';
import type { TimeBlockDto } from '@bridge/timeBlocks';
import {
  hexToRgba,
  minutesToClock,
  resolveTimeBlockSwatch,
  snapYToMinutes,
  utcIsoToDayClock,
  type PositionedTimeBlock,
} from './timeBlockModel';

interface TimeBlockLayerProps {
  currentDate: string;
  positionedBlocks: readonly PositionedTimeBlock[];
  hourHeight: number;
  isLoading: boolean;
  onCreateAtMinute: (startMin: number) => void;
  onCreateRange: (startMin: number, endMin: number) => void;
  onEditBlock: (block: TimeBlockDto) => void;
}

export const TimeBlockLayer: React.FC<TimeBlockLayerProps> = ({
  currentDate,
  positionedBlocks,
  hourHeight,
  isLoading,
  onCreateAtMinute,
  onCreateRange,
  onEditBlock,
}) => {
  const [labelAreaHover, setLabelAreaHover] = useState<{
    y: number;
    minutes: number;
  } | null>(null);

  const [dragSelection, setDragSelection] = useState<{
    startMin: number;
    currentMin: number;
  } | null>(null);
  const dragRef = useRef<{
    startMin: number;
    currentMin: number;
    moved: boolean;
  } | null>(null);

  const handleLabelAreaMouseMove = useCallback(
    (e: React.MouseEvent<HTMLDivElement>) => {
      const rect = e.currentTarget.getBoundingClientRect();
      const relativeY = e.clientY - rect.top;
      const minutes = snapYToMinutes(relativeY, hourHeight, 5);
      const snappedY = (minutes / 60) * hourHeight;
      setLabelAreaHover({ y: snappedY, minutes });
    },
    [hourHeight],
  );

  const handleLabelAreaMouseLeave = useCallback(() => {
    setLabelAreaHover(null);
  }, []);

  const handleAddButtonClick = useCallback(
    (e: React.MouseEvent) => {
      e.stopPropagation();
      if (!labelAreaHover) return;
      const startMin = labelAreaHover.minutes;
      setLabelAreaHover(null);
      onCreateAtMinute(startMin);
    },
    [labelAreaHover, onCreateAtMinute],
  );

  const handleRailPointerDown = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      if (e.button !== 0) return;
      e.currentTarget.setPointerCapture?.(e.pointerId);
      const rect = e.currentTarget.getBoundingClientRect();
      const startMin = snapYToMinutes(e.clientY - rect.top, hourHeight, 5);
      dragRef.current = { startMin, currentMin: startMin, moved: false };
    },
    [hourHeight],
  );

  const handleRailPointerMove = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      const active = dragRef.current;
      if (!active) return;
      const rect = e.currentTarget.getBoundingClientRect();
      const nextMin = snapYToMinutes(e.clientY - rect.top, hourHeight, 5, 24 * 60);
      if (Math.abs(nextMin - active.startMin) >= 15) {
        active.moved = true;
      }
      active.currentMin = nextMin;
      if (active.moved) {
        setDragSelection({ startMin: active.startMin, currentMin: nextMin });
      }
    },
    [hourHeight],
  );

  const handleRailPointerUp = useCallback(
    (e: React.PointerEvent<HTMLDivElement>) => {
      const active = dragRef.current;
      if (!active) return;
      e.currentTarget.releasePointerCapture?.(e.pointerId);
      dragRef.current = null;
      setDragSelection(null);
      setLabelAreaHover(null);
      if (active.moved) {
        const startMin = Math.min(active.startMin, active.currentMin);
        const endMin = Math.max(active.startMin, active.currentMin);
        onCreateRange(startMin, endMin > startMin ? endMin : Math.min(24 * 60, startMin + 15));
      } else {
        onCreateAtMinute(active.startMin);
      }
    },
    [onCreateAtMinute, onCreateRange],
  );

  const handleRailPointerCancel = useCallback(() => {
    dragRef.current = null;
    setDragSelection(null);
  }, []);

  const totalHeight = 24 * hourHeight;

  return (
    <>
      {/* 已有时段记录的背景色带层 - 从时间刻度右边横跨到最右边，位于缩略图之下 */}
      <div
        className="absolute left-16 right-0 top-0 pointer-events-none"
        style={{ height: `${totalHeight}px`, zIndex: 0 }}
      >
        {positionedBlocks.map(({ block, startHour, endHour }) => {
          const swatch = resolveTimeBlockSwatch(block.color);
          const baseColor = swatch.fill;
          const top = startHour * hourHeight;
          const height = Math.max(4, (endHour - startHour) * hourHeight);
          return (
            <div
              key={`wash-${block.id}`}
              data-testid={`time-block-band-${block.id}`}
              className="absolute left-0 right-0 rounded-sm pointer-events-auto cursor-pointer hover:opacity-80 transition-opacity duration-150"
              style={{
                top: `${top}px`,
                height: `${height}px`,
                backgroundColor: hexToRgba(baseColor, 0.5),
                borderLeft: `3px solid ${baseColor}`,
              }}
              onClick={() => onEditBlock(block)}
            />
          );
        })}
      </div>

      {/* 左侧标签列 (left-16 w-20, z-[3]) */}
      <div
        data-testid="time-blocks-label-area"
        title="点击添加时段，或拖动选择时间范围"
        className="absolute left-16 top-0 bottom-0 w-20 z-[3] select-none"
        onMouseMove={handleLabelAreaMouseMove}
        onMouseLeave={handleLabelAreaMouseLeave}
        onPointerDown={handleRailPointerDown}
        onPointerMove={handleRailPointerMove}
        onPointerUp={handleRailPointerUp}
        onPointerCancel={handleRailPointerCancel}
      >
        <div className="relative h-full">
          {positionedBlocks.map(({ block, startHour, endHour, lane, laneCount }) => {
            const swatch = resolveTimeBlockSwatch(block.color);
            const dotColor = swatch.fill;
            const top = startHour * hourHeight;
            const blockHeight = Math.max(18, (endHour - startHour) * hourHeight);
            const widthPct = 100 / laneCount;
            const startClock = utcIsoToDayClock(block.started_at, currentDate, false);
            const endClock = utcIsoToDayClock(block.ended_at, currentDate, true);

            return (
              <button
                key={`label-${block.id}`}
                type="button"
                aria-label={`时段记录 ${block.content}`}
                title={`${block.content} (${startClock}–${endClock})`}
                onPointerDown={(e) => e.stopPropagation()}
                onClick={(e) => {
                  e.stopPropagation();
                  onEditBlock(block);
                }}
                className="absolute flex flex-col items-center justify-center gap-0.5 px-1 cursor-pointer overflow-hidden transition-opacity duration-150 hover:opacity-80 bg-transparent border-0"
                style={{
                  top: `${top}px`,
                  height: `${blockHeight}px`,
                  left: `${lane * widthPct}%`,
                  width: `${widthPct}%`,
                  pointerEvents: 'auto',
                }}
              >
                <span
                  className="w-1.5 h-1.5 rounded-full shrink-0"
                  style={{ backgroundColor: dotColor }}
                />
                <span className="text-[10px] font-medium text-gray-700 break-all text-center leading-[1.15] line-clamp-3 overflow-hidden">
                  {block.content}
                </span>
              </button>
            );
          })}

          {/* 拖拽框选预览 */}
          {dragSelection && (
            <div
              aria-hidden
              className="absolute left-1 right-1 rounded-md border border-dashed border-indigo-400 bg-indigo-500/10 flex items-start justify-center pt-1 pointer-events-none"
              style={{
                top: `${(Math.min(dragSelection.startMin, dragSelection.currentMin) / 60) * hourHeight}px`,
                height: `${Math.max(
                  18,
                  (Math.max(15, Math.abs(dragSelection.currentMin - dragSelection.startMin)) / 60) *
                    hourHeight,
                )}px`,
              }}
            >
              <span className="px-1 py-0.5 rounded bg-indigo-500 text-white text-[8px] font-mono font-medium leading-none">
                {minutesToClock(Math.min(dragSelection.startMin, dragSelection.currentMin))}–
                {minutesToClock(
                  Math.max(
                    Math.min(dragSelection.startMin, dragSelection.currentMin) + 15,
                    Math.max(dragSelection.startMin, dragSelection.currentMin),
                  ),
                )}
              </span>
            </div>
          )}

          {/* 跟随鼠标的精致小巧添加胶囊 - 紧贴左侧时间轴 */}
          {labelAreaHover && !dragSelection && (
            <button
              type="button"
              data-testid="time-block-hover-add"
              aria-label={`在 ${minutesToClock(labelAreaHover.minutes)} 添加时段记录`}
              title={`在 ${minutesToClock(labelAreaHover.minutes)} 添加时段记录`}
              onPointerDown={(e) => e.stopPropagation()}
              onClick={handleAddButtonClick}
              className="absolute left-0 -translate-y-1/2 pointer-events-auto cursor-pointer transition-all duration-100 ease-out group z-[4] bg-transparent border-0 p-0"
              style={{
                top: `${Math.max(12, Math.min(totalHeight - 12, labelAreaHover.y))}px`,
              }}
            >
              <div
                className="flex flex-col items-center
                           bg-white/95 backdrop-blur-sm
                           rounded-md px-1 py-0.5
                           shadow-sm border border-gray-200
                           hover:bg-indigo-50 hover:border-indigo-300
                           hover:shadow-md
                           transition-all duration-150"
              >
                <span className="text-[8px] font-mono font-medium text-gray-500 group-hover:text-indigo-600 transition-colors leading-none">
                  {minutesToClock(labelAreaHover.minutes)}
                </span>
                <Plus
                  size={10}
                  className="text-gray-400 group-hover:text-indigo-600 transition-colors"
                />
              </div>
            </button>
          )}
        </div>
      </div>

      {/* 空状态提示 - 当日无时段记录且未悬停 */}
      {positionedBlocks.length === 0 && !isLoading && !labelAreaHover && !dragSelection && (
        <div className="absolute left-16 top-0 bottom-0 w-20 pointer-events-none z-[2]">
          <div className="sticky top-1/2 -translate-y-1/2 flex flex-col items-center justify-center gap-1 text-gray-300 py-8">
            <Plus size={18} />
            <span className="text-[10px] font-medium text-center leading-tight">
              移动到此处
              <br />
              添加时段记录
            </span>
          </div>
        </div>
      )}
    </>
  );
};
