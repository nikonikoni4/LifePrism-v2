import React, { useState } from 'react';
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
  const [showTooltip, setShowTooltip] = useState(false);

  const showText = percentage > 15;

  const showSimpleText = percentage > 10 && percentage <= 15;

  return (
    <span
      className="relative group/block"
      style={{
        width: `calc(${percentage}% - 2px)`, // 减去间隙
        marginRight: isLast ? '0' : '2px', // 色块间隙
      }}
      onMouseEnter={() => setShowTooltip(true)}
      onMouseLeave={() => setShowTooltip(false)}
    >
      {/* 色块本体 */}
      <span
        className="block h-full rounded-md overflow-hidden transition-all duration-200
                           group-hover/block:scale-[1.02] group-hover/block:shadow-lg
                           group-hover/block:z-10 relative"
        style={{
          background: `linear-gradient(135deg, ${color} 0%, ${adjustBrightness(color, -15)} 100%)`,
          boxShadow: `inset 0 1px 0 rgba(255,255,255,0.2), inset 0 -1px 0 rgba(0,0,0,0.1)`,
        }}
      >
        {/* 玻璃质感高光层 */}
        <span
          className="absolute inset-0 opacity-30 pointer-events-none"
          style={{
            background: 'linear-gradient(180deg, rgba(255,255,255,0.4) 0%, transparent 50%)',
          }}
        />

        {/* 文字内容 */}
        <span className="h-full flex items-center justify-center">
          {showText && (
            <span className="min-w-0 px-2 text-center leading-tight text-white">
              <span
                className="block font-bold truncate text-[10px]"
                style={{
                  textShadow: '0 1px 3px rgba(0,0,0,0.5), 0 0 8px rgba(0,0,0,0.3)',
                }}
              >
                {name}
              </span>
              <span
                className="block text-[9px] opacity-90 font-medium"
                style={{
                  textShadow: '0 1px 2px rgba(0,0,0,0.4)',
                }}
              >
                {formatDuration(duration)}
              </span>
              <span
                className="block text-[8px] opacity-75"
                style={{
                  textShadow: '0 1px 2px rgba(0,0,0,0.3)',
                }}
              >
                {percentage.toFixed(0)}%
              </span>
            </span>
          )}
          {showSimpleText && (
            <span
              className="text-[9px] font-bold text-white truncate px-1"
              style={{
                textShadow: '0 1px 3px rgba(0,0,0,0.5)',
              }}
            >
              {name}
            </span>
          )}
        </span>
      </span>

      {/* Tooltip */}
      {showTooltip && (
        <span
          className="absolute bottom-full left-1/2 -translate-x-1/2 mb-2 z-50
                                pointer-events-none animate-fade-in"
        >
          <span
            className="block bg-slate-900/95 backdrop-blur-sm text-white text-xs
                                    rounded-lg px-3 py-2 shadow-xl whitespace-nowrap
                                    border border-white/10"
          >
            <span className="block font-bold text-sm">{name}</span>
            <span className="block text-slate-300 mt-0.5">
              {formatDuration(duration)} · {percentage.toFixed(1)}%
            </span>
            {/* 小三角 */}
            <span
              className="absolute top-full left-1/2 -translate-x-1/2
                                        border-4 border-transparent border-t-slate-900/95"
            />
          </span>
        </span>
      )}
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
      <span className="absolute inset-2 flex items-stretch">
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
