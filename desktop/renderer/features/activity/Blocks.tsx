import React from 'react';
import { formatLocalClock } from '@renderer/shared/time';
import type { ActivityLogItem, TimelineBlockStats } from './timelineModel';
import { formatDuration } from './data';
/** 事件悬停浮窗组件 */
interface EventTooltipProps {
  event: ActivityLogItem;
  position: { x: number; y: number };
}

export const EventTooltip: React.FC<EventTooltipProps> = ({ event, position }) => {
  const startDate = new Date(event.started_at);
  const endDate = new Date(event.ended_at);

  const formatTimeStr = (date: Date) => formatLocalClock(date, { seconds: true });

  const formatDurationStr = (seconds: number) => {
    const hours = Math.floor(seconds / 3600);
    const minutes = Math.floor((seconds % 3600) / 60);
    const secs = Math.floor(seconds % 60);
    if (hours > 0) {
      return `${hours}小时 ${minutes}分 ${secs}秒`;
    }
    return `${minutes}分 ${secs}秒`;
  };

  return (
    <div
      className="fixed z-[100] bg-amber-50 border border-amber-300 rounded-md shadow-lg p-3 text-xs pointer-events-none"
      style={{
        left: `${position.x + 10}px`,
        top: `${position.y + 10}px`,
        minWidth: '200px',
        maxWidth: '320px',
      }}
    >
      <div className="grid gap-y-1" style={{ gridTemplateColumns: 'auto 1fr' }}>
        <span className="font-bold text-amber-800 pr-3">开始</span>
        <span className="text-amber-900">{formatTimeStr(startDate)}</span>
        <span className="font-bold text-amber-800 pr-3">结束</span>
        <span className="text-amber-900">{formatTimeStr(endDate)}</span>
        <span className="font-bold text-amber-800 pr-3">时长</span>
        <span className="text-amber-900">{formatDurationStr(event.duration)}</span>
        <span className="font-bold text-amber-800 pr-3">应用</span>
        <span className="text-amber-900 truncate" title={event.app}>
          {event.app}
        </span>
        <span className="font-bold text-amber-800 pr-3">窗口标题</span>
        <span className="text-amber-900 truncate" title={event.title}>
          {event.title}
        </span>
      </div>
    </div>
  );
};

interface ThumbnailBlockProps {
  blockData: TimelineBlockStats;
  interval: string;
  height: number;
  maxCategories: number;
  isSelected: boolean;
  onClick: () => void;
}

/** 单个分类色块组件 */
interface CategoryBlockProps {
  name: string;
  color: string;
  percentage: number;
  duration: number;
  isLast?: boolean;
}

const CategoryBlock: React.FC<CategoryBlockProps> = ({
  name,
  color,
  percentage,
  duration,
  isLast = false,
}) => {
  const details = `${name} · ${formatDuration(duration)} · ${percentage.toFixed(1)}%`;
  return (
    <span
      className="activity-segment relative h-full overflow-hidden rounded-md"
      title={details}
      style={{
        width: `calc(${percentage}% - 2px)`,
        marginRight: isLast ? 0 : 2,
        background: `linear-gradient(135deg, color-mix(in srgb, ${color} 78%, white), ${color})`,
      }}
    >
      <span className="activity-segment-label">
        <strong>{name}</strong>
        <span>{formatDuration(duration)}</span>
        <span>{percentage.toFixed(0)}%</span>
      </span>
    </span>
  );
};

/** 调整颜色亮度的辅助函数 */
export const adjustBrightness = (hex: string, percent: number): string => {
  const color = hex.replace('#', '');
  const r = Math.max(0, Math.min(255, parseInt(color.slice(0, 2), 16) + percent));
  const g = Math.max(0, Math.min(255, parseInt(color.slice(2, 4), 16) + percent));
  const b = Math.max(0, Math.min(255, parseInt(color.slice(4, 6), 16) + percent));
  return `#${r.toString(16).padStart(2, '0')}${g.toString(16).padStart(2, '0')}${b.toString(16).padStart(2, '0')}`;
};
export const ThumbnailBlock: React.FC<ThumbnailBlockProps> = ({
  blockData,
  interval,
  height,
  maxCategories,
  isSelected,
  onClick,
}) => {
  const topCategories = blockData.categories.slice(0, maxCategories);
  const otherCategories = blockData.categories.slice(maxCategories);

  let otherPercentage = 0;
  let otherDuration = 0;
  let otherName = '其他';
  let otherColor = '#9CA3AF';

  if (otherCategories.length > 0) {
    otherDuration = otherCategories.reduce((sum, cat) => sum + cat.duration, 0);
    otherPercentage = otherCategories.reduce((sum, cat) => sum + cat.percentage, 0);
    const firstOther = otherCategories[0]!;
    otherName = `${firstOther.name}等...`;
    otherColor = firstOther.color;
  }

  const summary = blockData.categories.map((cat) => cat.name + ' ' + formatDuration(cat.duration)).join('，');
  return (
    <button
      type="button"
      aria-label={`${interval}，${summary || '暂无电脑活动'}`}
      aria-pressed={isSelected}
      tabIndex={blockData.categories.length || isSelected || blockData.start_hour === 0 ? 0 : -1}
      onKeyDown={(event) => {
        if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
        event.preventDefault();
        const current = event.currentTarget;
        const next = event.key === 'ArrowDown' ? current.nextElementSibling : current.previousElementSibling;
        if (next instanceof HTMLButtonElement) next.focus();
      }}
      className={`block w-full relative group cursor-pointer transition-colors z-[1] focus-visible:ring-2 focus-visible:ring-blue-700 focus-visible:ring-inset ${
        isSelected
          ? 'ring-2 ring-indigo-500 ring-inset bg-indigo-50/50 shadow-inner'
          : 'hover:bg-white/30 hover:shadow-sm'
      }`}
      style={{
        height: `${height}px`,

        background: isSelected ? 'rgba(238, 242, 255, 0.5)' : 'transparent',
      }}
      onClick={onClick}
    >
      {/* 底部分隔线 */}
      <span className="absolute bottom-0 left-0 right-0 h-px bg-gradient-to-r from-transparent via-gray-200 to-transparent" />

      {/* 横向堆叠条容器 */}
      <span className="absolute inset-x-2 flex items-stretch" style={{ insetBlock: Math.min(8, height * 0.07) }}>
        {/* Top N 分类 */}
        {topCategories.map((cat, index) => (
          <CategoryBlock
            key={cat.id}

            name={cat.name}
            color={cat.color}
            percentage={cat.percentage}
            duration={cat.duration}
            isLast={
              index === topCategories.length - 1 && otherPercentage === 0 && blockData.empty_percentage === 0
            }
          />
        ))}

        {/* 其他分类 */}
        {otherPercentage > 0 && (
          <CategoryBlock
            name={otherName}
            color={otherColor}
            percentage={otherPercentage}
            duration={otherDuration}
            isLast={blockData.empty_percentage === 0}
          />
        )}

        {/* 空白时间 */}
        {blockData.empty_percentage > 0 && (
          <span
            className="rounded-md transition-all duration-200"
            style={{
              width: `calc(${blockData.empty_percentage}% - 2px)`,
              background: 'repeating-linear-gradient(45deg, #f3f4f6, #f3f4f6 4px, #e5e7eb 4px, #e5e7eb 8px)',
              opacity: 0.6,
            }}
          />
        )}
      </span>
    </button>
  );
};
