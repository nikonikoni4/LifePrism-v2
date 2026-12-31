import React, { useState, useEffect, useRef, useCallback, useLayoutEffect, useMemo } from 'react';
import {
  Plus,
  ChevronLeft,
  ChevronRight,
  Calendar,
  Monitor,
  AlertCircle,
  Clock,
  Tag,
  Loader2,
  X,
  Save,
  Undo2,
  Trash2,
} from 'lucide-react';

import type { TimeBlockDto } from '@bridge/timeBlocks';
import { useFollowTodayDate } from '@renderer/shared/time';
import { Dialog } from './Dialog';
import { TimeBlockLayer } from './TimeBlockLayer';
import { TimeBlockModal, type TimeBlockDraftValue } from './TimeBlockModal';
import {
  currentLocalClock,
  dayClockToUtcIso,
  getRandomTimeBlockColor,
  layoutTimeBlocksForDay,
  minutesToClock,
  utcIsoToDayClock,
  utcIsoToDaySeconds,
} from './timeBlockModel';
import { lazy, Suspense } from 'react';
import {
  bounds,
  dateKey as formatDateToYYYYMMDD,
  parseLocalDate,
  clock,
  formatDuration,
  useDay,
  useDayTimeBlocks,
  useTimeBlockMutation,
  useEdit,
  useCategories,
  message,
} from './data';
import {
  groupLogsByHour,
  getHourEventStyle,
  asLog,
  blocks,
  type ActivityLogItem,
  type ThumbnailConfig,
} from './timelineModel';
import { EventTooltip, ThumbnailBlock, adjustBrightness } from './Blocks';
import { softenColor, disabledColor } from './colors';
const Overview = lazy(() => import('./Overview').then((m) => ({ default: m.Overview })));
type SelectedTimeRange = { startHour: number; endHour: number };
/** 格式化时间（小时浮点数 → "HH:MM"） */
const formatTime = (time: number): string => {
  const h = Math.floor(time);
  const m = Math.round((time - h) * 60);
  return `${h.toString().padStart(2, '0')}:${m.toString().padStart(2, '0')}`;
};
const Timeline: React.FC<{ initialDay?: string; captureAction: React.ReactNode }> = ({
  initialDay,
  captureAction,
}) => {
  // === 日期状态 ===
  const [currentDate, setCurrentDate, today] = useFollowTodayDate(initialDay);
  const dateInputRef = useRef<HTMLInputElement>(null);

  // === 缩略图配置 ===
  const [thumbnailConfig, setThumbnailConfig] = useState<ThumbnailConfig>({
    enabled: true,
    hourGranularity: 1,
    categoryLevel: 'main',
    maxCategories: 3,
  });

  const [minDurationFilter, setMinDurationFilter] = useState<number>(3);

  // === 选中状态 ===
  const [selectedEventId, setSelectedEventId] = useState<string | null>(null);
  const [selectedTimeRange, setSelectedTimeRange] = useState<SelectedTimeRange | null>(null);
  const [hoveredEventId, setHoveredEventId] = useState<string | null>(null);
  const [mousePosition, setMousePosition] = useState<{ x: number; y: number }>({ x: 0, y: 0 });

  const [editedCategory, setEditedCategory] = useState<string | null>(null);
  const [editedSubCategory, setEditedSubCategory] = useState<string | null>(null);
  // === 缩放配置 ===
  const MIN_HOUR_HEIGHT = 30;
  const MAX_HOUR_HEIGHT = 1200;
  const DEFAULT_HOUR_HEIGHT = 100;
  const ZOOM_STEP = 1.15;
  const [hourHeight, setHourHeight] = useState<number>(DEFAULT_HOUR_HEIGHT);
  const timelineContainerRef = useRef<HTMLDivElement>(null);
  const pendingZoomRef = useRef<{ height: number; scrollTop: number } | null>(null);

  const HOUR_HEIGHT = hourHeight;
  const zoomPercentage = Math.round((hourHeight / DEFAULT_HOUR_HEIGHT) * 100);

  const { categories, query: categoryQuery } = useCategories();
  const query = useDay(currentDate);
  const timeBlocksQuery = useDayTimeBlocks(currentDate);
  const timeBlockMutation = useTimeBlockMutation();
  const timeBlocks = useMemo(() => timeBlocksQuery.data ?? [], [timeBlocksQuery.data]);
  const positionedBlocks = useMemo(
    () => layoutTimeBlocksForDay(timeBlocks, currentDate),
    [timeBlocks, currentDate],
  );
  const [blockModal, setBlockModal] = useState<
    | { mode: 'create'; initial: TimeBlockDraftValue }
    | { mode: 'edit'; block: TimeBlockDto; initial: TimeBlockDraftValue }
    | null
  >(null);
  const activityLogs = useMemo(() => query.data?.map(asLog) ?? [], [query.data]);
  const hasActivity = activityLogs.length > 0;
  const thumbnailData = useMemo(
    () =>
      blocks(activityLogs, categories, currentDate, thumbnailConfig, (color) =>
        softenColor(color, 'thumbnail'),
      ),
    [activityLogs, categories, currentDate, thumbnailConfig],
  );
  const edit = useEdit();
  const isSaving = edit.isPending;
  const [deleting, setDeleting] = useState<string | null>(null);
  const [showSaveDialog, setShowSaveDialog] = useState(false);
  const [syncHistory, setSyncHistory] = useState(false);
  const [syncStart, setSyncStart] = useState('');
  const [syncEnd, setSyncEnd] = useState('');
  const pending = activityLogs.find((e) => e.id === deleting);
  const select = (id: string | null) => {
    setSelectedTimeRange(null);
    setSelectedEventId(id);
    setShowSaveDialog(false);
    setSyncHistory(false);
    setSyncStart('');
    setSyncEnd('');
    edit.reset();
  };
  const handleCloseOverview = () => setSelectedTimeRange(null);
  const handleDateChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    if (e.target.value && e.target.value !== currentDate && canChangeSelection()) setCurrentDate(e.target.value);
  };
  const handleCalendarClick = () => dateInputRef.current?.showPicker();
  useEffect(() => {
    setSelectedEventId(null);
    setSelectedTimeRange(null);
    setHoveredEventId(null);
  }, [currentDate, thumbnailConfig.hourGranularity]);
  const openCreateAtMinute = useCallback(
    (startMin: number) => {
      timeBlockMutation.reset();
      const clampedStart = Math.max(0, Math.min(23 * 60 + 55, startMin));
      const nowClock = currentLocalClock();
      setBlockModal({
        mode: 'create',
        initial: {
          content: '',
          startClock: minutesToClock(clampedStart),
          endClock: nowClock.clock,
          startSeconds: 0,
          endSeconds: nowClock.seconds,
          color: getRandomTimeBlockColor(),
        },
      });
    },
    [timeBlockMutation],
  );

  const openCreateBlockModal = useCallback(
    (startMin: number, endMin: number) => {
      timeBlockMutation.reset();
      const clampedStart = Math.max(0, Math.min(23 * 60 + 55, startMin));
      const rawEnd = Math.min(24 * 60, Math.max(clampedStart + 5, endMin));
      const clampedEnd = rawEnd >= 24 * 60 ? 23 * 60 + 59 : rawEnd;
      setBlockModal({
        mode: 'create',
        initial: {
          content: '',
          startClock: minutesToClock(clampedStart),
          endClock: minutesToClock(clampedEnd),
          startSeconds: 0,
          endSeconds: 0,
          color: getRandomTimeBlockColor(),
        },
      });
    },
    [timeBlockMutation],
  );

  const openEditBlockModal = useCallback(
    (block: TimeBlockDto) => {
      timeBlockMutation.reset();
      const endRaw = utcIsoToDayClock(block.ended_at, currentDate, true);
      setBlockModal({
        mode: 'edit',
        block,
        initial: {
          content: block.content,
          startClock: utcIsoToDayClock(block.started_at, currentDate, false),
          endClock: endRaw === '24:00' ? '23:59' : endRaw,
          startSeconds: utcIsoToDaySeconds(block.started_at, currentDate, false),
          endSeconds: utcIsoToDaySeconds(block.ended_at, currentDate, true),
          color: block.color,
        },
      });
    },
    [currentDate, timeBlockMutation],
  );

  const handleSaveTimeBlock = (draft: TimeBlockDraftValue) => {
    if (!blockModal) return;
    const started_at = dayClockToUtcIso(currentDate, draft.startClock, draft.startSeconds ?? 0);
    const ended_at = dayClockToUtcIso(currentDate, draft.endClock, draft.endSeconds ?? 0);
    if (!started_at || !ended_at) return;
    if (blockModal.mode === 'create') {
      timeBlockMutation.mutate(
        {
          kind: 'create',
          data: { content: draft.content, started_at, ended_at, color: draft.color },
        },
        { onSuccess: () => setBlockModal(null) },
      );
    } else {
      timeBlockMutation.mutate(
        {
          kind: 'update',
          data: {
            id: blockModal.block.id,
            content: draft.content,
            started_at,
            ended_at,
            color: draft.color,
            expected_state: 'active',
            expected_sync_seq: blockModal.block.sync_seq,
            expected_instance_id: blockModal.block.instance_id,
          },
        },
        { onSuccess: () => setBlockModal(null) },
      );
    }
  };

  const handleDeleteTimeBlock = () => {
    if (!blockModal || blockModal.mode !== 'edit') return;
    timeBlockMutation.mutate(
      {
        kind: 'remove',
        data: {
          id: blockModal.block.id,
          expected_state: 'active',
          expected_sync_seq: blockModal.block.sync_seq,
          expected_instance_id: blockModal.block.instance_id,
        },
      },
      { onSuccess: () => setBlockModal(null) },
    );
  };

  const scrolled = useRef('');
  useLayoutEffect(() => {
    const firstLogStart = activityLogs[0]?.start;
    const firstBlockStart = timeBlocks[0] ? Date.parse(timeBlocks[0].started_at) : undefined;
    const earliest =
      firstLogStart !== undefined && firstBlockStart !== undefined
        ? Math.min(firstLogStart, firstBlockStart)
        : (firstLogStart ?? firstBlockStart);
    if (
      !categoryQuery.isPending &&
      timelineContainerRef.current &&
      scrolled.current !== currentDate &&
      earliest !== undefined
    ) {
      const dayStart = parseLocalDate(currentDate).getTime();
      const clampedStart = Math.max(earliest, dayStart);
      const startDt = new Date(clampedStart);
      const hour = startDt.getHours() + startDt.getMinutes() / 60;
      timelineContainerRef.current.scrollTop = Math.floor(hour) * hourHeight - 14;
      scrolled.current = currentDate;
    }
  }, [activityLogs, timeBlocks, currentDate, hourHeight, categoryQuery.isPending]);
  const categoryColorMap = useMemo(() => {
    const map = new Map<string, string>();
    categories.forEach((cat) => {
      if (cat.color) {
        map.set(cat.id, cat.enabled ? cat.color : disabledColor);
      }
    });
    return map;
  }, [categories]);

  /**
   * 获取事件的柔和分类颜色（用于非缩略图模式）
   * 将原始 500 系列颜色转换为 300 系列柔和颜色
   */
  const getEventCategoryColor = useCallback(
    (log: ActivityLogItem): string | null => {
      if (!log.category_id) return null;
      const color = categoryColorMap.get(log.category_id);
      return color && color !== disabledColor ? softenColor(color) : (color ?? null);
    },
    [categoryColorMap],
  );
  const handlePrevDay = () => {
    const date = parseLocalDate(currentDate);
    date.setDate(date.getDate() - 1);
    if (canChangeSelection()) setCurrentDate(formatDateToYYYYMMDD(date));
  };

  const handleNextDay = () => {
    const date = parseLocalDate(currentDate);
    date.setDate(date.getDate() + 1);
    if (canChangeSelection()) setCurrentDate(formatDateToYYYYMMDD(date));
  };

  // =========================================================================
  // 分类编辑
  // =========================================================================

  const selectedEvent = activityLogs.find((e) => e.id === selectedEventId);

  useEffect(() => {
    if (selectedEvent) {
      setEditedCategory(selectedEvent.category_id || null);
      setEditedSubCategory(selectedEvent.subcategory_id || null);
    } else {
      setEditedCategory(null);
      setEditedSubCategory(null);
    }
  }, [selectedEventId, selectedEvent?.category_id, selectedEvent?.subcategory_id]);

  const hasChanges =
    selectedEvent &&
    (editedCategory !== (selectedEvent.category_id || null) ||
      editedSubCategory !== (selectedEvent.subcategory_id || null));

  const canChangeSelection = useCallback(
    () => !isSaving && (!hasChanges || window.confirm('放弃未保存的分类修改？')),
    [hasChanges, isSaving],
  );
  useEffect(() => {
    if (!hasChanges && !isSaving) return;
    const guard = (event: Event) => {
      if (!event.defaultPrevented && !canChangeSelection()) event.preventDefault();
    };
    window.addEventListener('lifeprism-before-navigation', guard);
    return () => window.removeEventListener('lifeprism-before-navigation', guard);
  }, [canChangeSelection, hasChanges, isSaving]);
  const handleCategoryChange = (categoryId: string) => {
    if (categoryId === editedCategory) return;
    setEditedCategory(categoryId);
    setEditedSubCategory(null);
  };

  const syncInvalid = syncHistory && !!syncStart && !!syncEnd && syncStart > syncEnd;

  const handleSaveCategory = () => {
    if (!selectedEvent || !editedCategory || syncInvalid) return;
    const sync = syncHistory
      ? {
          start: syncStart ? bounds(syncStart).start : null,
          end: syncEnd ? bounds(syncEnd).end : null,
        }
      : undefined;
    edit.mutate(
      {
        kind: 'labels',
        data: {
          ids: [selectedEvent.id],
          target: { category_id: editedCategory, subcategory_id: editedSubCategory },
          remember: false,
          ...(sync ? { sync } : {}),
        },
      },
      {
        onSuccess: () => {
          setShowSaveDialog(false);
          setSyncHistory(false);
          setSyncStart('');
          setSyncEnd('');
        },
      },
    );
  };
  const activeCategoryDef = editedCategory ? categories.find((c) => c.id === editedCategory) : null;

  // =========================================================================
  // 缩放处理
  // =========================================================================

  const handleWheel = useCallback(
    (e: WheelEvent) => {
      if (!e.ctrlKey) return;
      e.preventDefault();

      const container = timelineContainerRef.current;
      if (!container) return;

      const rect = container.getBoundingClientRect();
      const mouseY = e.clientY - rect.top + container.scrollTop;
      const mouseTimePosition = mouseY / hourHeight;

      const zoomIn = e.deltaY < 0;
      const newHeight = zoomIn
        ? Math.min(hourHeight * ZOOM_STEP, MAX_HOUR_HEIGHT)
        : Math.max(hourHeight / ZOOM_STEP, MIN_HOUR_HEIGHT);

      if (Math.abs(newHeight - hourHeight) < 0.1) return;

      const newMouseY = mouseTimePosition * newHeight;
      const newScrollTop = Math.max(0, newMouseY - (e.clientY - rect.top));

      pendingZoomRef.current = { height: newHeight, scrollTop: newScrollTop };
      setHourHeight(newHeight);
    },
    [hourHeight],
  );

  useLayoutEffect(() => {
    if (pendingZoomRef.current && timelineContainerRef.current) {
      timelineContainerRef.current.scrollTop = pendingZoomRef.current.scrollTop;
      pendingZoomRef.current = null;
    }
  }, [hourHeight]);

  useEffect(() => {
    const container = timelineContainerRef.current;
    if (!container) return;

    container.addEventListener('wheel', handleWheel, { passive: false });
    return () => container.removeEventListener('wheel', handleWheel);
  }, [handleWheel]);

  // =========================================================================
  // 刻度计算
  // =========================================================================

  const MIN_TICK_HEIGHT = 15;

  const getScaleIntervals = (height: number): { majorInterval: number; minorInterval: number } => {
    if (height >= 400) {
      return { majorInterval: 5 / 60, minorInterval: 1 / 60 };
    } else if (height >= 180) {
      return { majorInterval: 0.25, minorInterval: 5 / 60 };
    } else if (height >= 100) {
      return { majorInterval: 0.5, minorInterval: 0.25 };
    } else if (height >= 60) {
      return { majorInterval: 1, minorInterval: 0.5 };
    } else {
      return { majorInterval: 2, minorInterval: 1 };
    }
  };

  const { majorInterval, minorInterval } = getScaleIntervals(hourHeight);

  const majorTicks = useMemo(() => {
    const ticks: number[] = [];
    for (let i = 0; i <= 24; i += majorInterval) {
      ticks.push(Math.round(i * 1000) / 1000);
    }
    return ticks;
  }, [majorInterval]);

  const minorTicks = useMemo(() => {
    const ticks: number[] = [];
    const minorTickHeight = HOUR_HEIGHT * minorInterval;
    if (minorTickHeight >= MIN_TICK_HEIGHT) {
      for (let i = 0; i < 24; i += minorInterval) {
        const rounded = Math.round(i * 1000) / 1000;
        if (!majorTicks.some((t) => Math.abs(t - rounded) < 0.001)) {
          ticks.push(rounded);
        }
      }
    }
    return ticks;
  }, [HOUR_HEIGHT, minorInterval, majorTicks]);

  const formattedDateLabel = parseLocalDate(currentDate).toLocaleDateString('zh-CN', {
    month: 'short',
    day: 'numeric',
    year: 'numeric',
  });

  return (
    <div className="flex flex-col h-full">
      {/* Top Filter Bar */}
      <div className="flex-shrink-0 bg-white border-b border-gray-200 px-5 py-3 flex flex-wrap justify-between items-center gap-x-3 gap-y-2 z-20 sticky top-0">
        <div className="flex flex-wrap items-center gap-3">
          {/* 日期导航 */}
          <div className="flex items-center gap-2 bg-gray-50 p-1 rounded-lg border border-gray-200 relative">
            <button
              onClick={handlePrevDay}
              aria-label="前一天"
              className="p-1.5 hover:bg-white rounded-md shadow-sm transition-all z-10"
            >
              <ChevronLeft size={16} className="text-gray-500" />
            </button>
            <div
              className="flex items-center gap-2 px-2 relative cursor-pointer rounded focus-within:ring-2 focus-within:ring-indigo-500"
              onClick={handleCalendarClick}
            >
              <input
                ref={dateInputRef}
                aria-label="时间线日期"
                type="date"
                value={currentDate}
                onChange={handleDateChange}
                className="absolute inset-0 opacity-0 cursor-pointer z-20 w-full h-full pointer-events-none"
              />
              <Calendar size={16} className="text-gray-400 pointer-events-none" />
              <span className="text-sm font-bold text-gray-700 pointer-events-none whitespace-nowrap">
                {formattedDateLabel}
              </span>
            </div>
            <button
              onClick={handleNextDay}
              aria-label="后一天"
              className="p-1.5 hover:bg-white rounded-md shadow-sm transition-all z-10"
            >
              <ChevronRight size={16} className="text-gray-500" />
            </button>
          </div>

          {currentDate !== today && (
            <button
              type="button"
              className="rounded-md px-2 py-2 text-sm font-medium text-indigo-700 hover:bg-indigo-50"
              onClick={() => { if (canChangeSelection()) setCurrentDate(today); }}
            >
              回到今天
            </button>
          )}
          <button
            type="button"
            className="inline-flex items-center gap-1.5 rounded-lg bg-indigo-600 px-3 py-2 text-sm font-medium text-white hover:bg-indigo-700"
            onClick={() => {
              const now = new Date();
              const end = Math.max(5, now.getHours() * 60 + now.getMinutes());
              openCreateBlockModal(Math.max(0, end - 30), end);
            }}
          >
            <Plus size={16} />添加时段
          </button>

          <label className="flex items-center gap-1.5 text-xs text-slate-600" title="也可以用 Ctrl + 滚轮缩放">
            缩放
            <select
              className="rounded-md border border-gray-200 bg-white p-1.5"
              value={zoomPercentage}
              onChange={(e) => setHourHeight(DEFAULT_HOUR_HEIGHT * Number(e.target.value) / 100)}
            >
              {[...new Set([50, 75, 100, 125, 150, 200, 300, zoomPercentage])]
                .sort((a, b) => a - b).map((zoom) => (
                  <option key={zoom} value={zoom}>{zoom}%</option>
                ))}
            </select>
          </label>

        </div>

        {hasActivity ? (
          <div className="flex flex-wrap items-center gap-2 whitespace-nowrap">
            <div role="group" aria-label="电脑活动显示方式" className="flex gap-0.5 rounded-lg bg-slate-100 p-1">
              {(['缩略图', '活动明细'] as const).map((label) => {
                const enabled = label === '缩略图';
                const active = thumbnailConfig.enabled === enabled;
                return (
                  <button
                    type="button"
                    key={label}
                    aria-pressed={active}
                    className={`px-3 py-1.5 text-xs font-medium rounded-md ${
                      active ? 'bg-white text-indigo-700 shadow-sm' : 'text-slate-600 hover:text-slate-900'
                    }`}
                    onClick={() => {
                      if (active || !canChangeSelection()) return;
                      select(null);
                      setThumbnailConfig((prev) => ({ ...prev, enabled }));
                    }}
                  >
                    {label}
                  </button>
                );
              })}
            </div>
            {thumbnailConfig.enabled ? (
              <>
                {/* 时间粒度 */}
                <select
                  aria-label="缩略图时间间隔"
                  value={thumbnailConfig.hourGranularity}
                  onChange={(e) =>
                    setThumbnailConfig((prev) => ({
                      ...prev,
                      hourGranularity: Number(e.target.value),
                    }))
                  }
                  className="text-xs border border-slate-300 rounded-md px-2 py-1.5 bg-white"
                >
                  <option value={1}>1小时</option>
                  <option value={2}>2小时</option>
                  <option value={3}>3小时</option>
                  <option value={4}>4小时</option>
                  <option value={6}>6小时</option>
                </select>

                {/* 分类级别 */}
                <select
                  aria-label="缩略图分类层级"
                  value={thumbnailConfig.categoryLevel}
                  onChange={(e) =>
                    setThumbnailConfig((prev) => ({
                      ...prev,
                      categoryLevel: e.target.value as ThumbnailConfig['categoryLevel'],
                    }))
                  }
                  className="text-xs border border-slate-300 rounded-md px-2 py-1.5 bg-white"
                >
                  <option value="main">主分类</option>
                  <option value="sub">子分类</option>
                </select>

                {/* 显示数量 */}
                <div className="flex items-center gap-1">
                  <span className="text-xs text-slate-600">显示前</span>
                  <input
                    type="number"
                    min={1}
                    max={5}
                    value={thumbnailConfig.maxCategories}
                    onChange={(e) =>
                      setThumbnailConfig((prev) => ({
                        ...prev,
                        maxCategories: Math.max(1, Math.min(5, Number(e.target.value))),
                      }))
                    }
                    className="w-12 text-xs border border-slate-300 rounded-md px-1 py-1.5 text-center"
                    aria-label="显示分类数量"
                  />
                  <span className="text-xs text-slate-600">项</span>
                </div>
              </>
            ) : (
              <div className="flex items-center gap-2 bg-gray-50 px-3 py-1.5 rounded-lg border border-gray-200 whitespace-nowrap">
                <span className="text-xs font-medium text-gray-600">最短时长</span>
                <input
                  type="number"
                  min={0}
                  aria-label="忽略短于多少分钟的活动"
                  value={minDurationFilter}
                  onChange={(e) => {
                    if (!canChangeSelection()) return;
                    setMinDurationFilter(Math.max(0, Number(e.target.value)));
                    select(null);
                  }}
                  className="w-16 text-xs border border-slate-300 rounded-md px-2 py-1.5 text-center"
                  placeholder="0"
                />
                <span className="text-xs text-gray-500">分钟</span>
              </div>
            )}
          </div>
        ) : query.isSuccess && categoryQuery.isSuccess ? (
          <div className="flex flex-wrap items-center gap-2 text-sm text-slate-600 [&>button]:mt-0">
            <Monitor size={17} aria-hidden="true" />
            当天暂无电脑活动
            {currentDate === today && captureAction}
          </div>
        ) : null}
      </div>

      {/* 时段记录加载异常提示（不阻塞电脑活动时间线） */}
      {timeBlocksQuery.isError && (
        <div
          role="alert"
          className="flex-shrink-0 bg-amber-50 border-b border-amber-200 px-5 py-2 text-xs text-amber-800 flex items-center justify-between gap-3"
        >
          <span>{message(timeBlocksQuery.error) || '加载时段记录失败'}</span>
          <button
            type="button"
            onClick={() => void timeBlocksQuery.refetch()}
            className="text-amber-700 hover:text-amber-900 font-medium underline shrink-0"
          >
            重试
          </button>
        </div>
      )}

      {/* Main Content Area */}
      <div className="flex flex-1 overflow-hidden">
        {/* Left Column: Vertical Timeline Feed */}
        <div
          ref={timelineContainerRef}
          className="flex-1 min-w-0 h-full overflow-y-auto relative bg-[#FAFAFA]"
        >
          {query.isPending || categoryQuery.isPending ? (
            <div role="status" aria-label="加载时间线" className="p-10 flex justify-center">
              <Loader2 className="animate-spin text-indigo-500" />
            </div>
          ) : query.isError || categoryQuery.isError ? (
            <div role="alert" className="p-6 text-red-600 text-center">
              <AlertCircle className="mx-auto" />
              加载时间线失败{' '}
              <button
                onClick={() => {
                  void query.refetch();
                  void categoryQuery.refetch();
                }}
              >
                重试
              </button>
            </div>
          ) : (
            <>
              <div className="relative" style={{ height: `${24 * HOUR_HEIGHT}px` }}>
                {/* Time Ruler - 时间刻度区域 (w-16 = 64px) */}
                <div className="absolute left-0 top-0 bottom-0 w-16 border-r border-dashed border-gray-200 bg-white z-10">
                  {majorTicks.map((t) => (
                    <div
                      key={t}
                      className="absolute w-full flex justify-end pr-2 text-[11px] font-mono font-medium text-slate-500"
                      style={{ top: `${Math.max(0, Math.min(t * HOUR_HEIGHT - 8, 24 * HOUR_HEIGHT - 17))}px` }}
                    >
                      {formatTime(t)}
                    </div>
                  ))}
                </div>

                {/* Label Area 背景底色 (left-16 w-20 = 80px) */}
                <div className="absolute left-16 top-0 bottom-0 w-20 bg-white/50 z-0 pointer-events-none" />

                {/* 时段记录层（背景色带 + 左侧标签列 + 悬停添加胶囊 + 空态提示） */}
                <TimeBlockLayer
                  currentDate={currentDate}
                  positionedBlocks={positionedBlocks}
                  hourHeight={HOUR_HEIGHT}
                  fullWidth={!hasActivity}
                  onCreateAtMinute={openCreateAtMinute}
                  onCreateRange={openCreateBlockModal}
                  onEditBlock={openEditBlockModal}
                />

                {/* Major Grid Lines */}
                {majorTicks.map((t) => (
                  <div
                    key={`major-${t}`}
                    className={`absolute right-0 border-t border-gray-200 pointer-events-none ${hasActivity ? 'left-36' : 'left-16'}`}
                    style={{ top: `${t * HOUR_HEIGHT}px` }}
                  />
                ))}

                {/* Minor Grid Lines */}
                {minorTicks.map((t) => (
                  <div
                    key={`minor-${t}`}
                    className={`absolute right-0 border-t border-gray-100 pointer-events-none ${hasActivity ? 'left-36' : 'left-16'}`}
                    style={{ top: `${t * HOUR_HEIGHT}px` }}
                  />
                ))}

                {/* === 条件渲染：缩略图 OR 事件详情 === */}
                {!hasActivity ? null : thumbnailConfig.enabled ? (
                  /* 缩略图视图 */
                  <div className="absolute left-36 right-0 top-0 bottom-0 z-[1]" role="group" aria-label="活动时段" aria-description="使用上下方向键切换时段">
                    {thumbnailData.map((block) => (
                      <ThumbnailBlock
                        key={block.start_hour}
                        blockData={block}
                        interval={`${formatTime(block.start_hour)} 至 ${formatTime(block.end_hour)}`}
                        height={HOUR_HEIGHT * thumbnailConfig.hourGranularity}
                        maxCategories={thumbnailConfig.maxCategories}
                        isSelected={selectedTimeRange?.startHour === block.start_hour}
                        onClick={() => {
                          setSelectedEventId(null);
                          setSelectedTimeRange({ startHour: block.start_hour, endHour: block.end_hour });
                        }}
                      />
                    ))}
                  </div>
                ) : (
                  /* 事件详情视图 */
                  <>
                    {activityLogs.length > 0 && !activityLogs.some((log) => log.duration >= minDurationFilter * 60) && (
                      <div className="sticky top-1/3 ml-36 text-center text-slate-600 text-sm p-5 pointer-events-none">
                        <Monitor className="mx-auto mb-2" />
                        没有符合时长过滤条件的活动
                      </div>
                    )}
                    {/* 水平小时行布局 */}
                    {(() => {
                      const filteredLogs = activityLogs.filter((log) => {
                        const durationMinutes = log.duration / 60;
                        return durationMinutes >= minDurationFilter;
                      });
                      const groupedLogs = groupLogsByHour(filteredLogs, currentDate);
                      const hoveredEvent = hoveredEventId
                        ? activityLogs.find((e) => e.id === hoveredEventId)
                        : null;

                      return (
                        <>
                          {/* 24小时行 */}
                          {Array.from({ length: 24 }, (_, hour) => {
                            const hourLogs = groupedLogs.get(hour) || [];
                            return (
                              <div
                                key={hour}
                                className="absolute left-36 right-4 z-[1] pointer-events-none"
                                style={{
                                  top: `${hour * HOUR_HEIGHT}px`,
                                  height: `${HOUR_HEIGHT}px`,
                                }}
                              >
                                {/* 小时行内的事件 */}
                                <div className="relative h-full">
                                  {hourLogs.map((log) => {
                                    const style = getHourEventStyle(log, hour, currentDate);
                                    const isSelected = selectedEventId === log.id;
                                    const isHovered = hoveredEventId === log.id;

                                    // 获取该事件的分类颜色
                                    const categoryColor = getEventCategoryColor(log);
                                    const hasCategoryColor = !!categoryColor;

                                    return (
                                      <button
                                        aria-label={log.app + ' ' + log.title + ' ' + clock(log.started_at)}
                                        key={`${log.id}-${hour}`}
                                        className={`pointer-events-auto absolute top-1 bottom-1 rounded border cursor-pointer transition-all overflow-hidden ${
                                          isSelected ? 'ring-2 ring-indigo-300 z-20' : isHovered ? 'z-10' : ''
                                        }`}
                                        style={{
                                          left: style.left,
                                          width: style.width,
                                          backgroundColor: isSelected
                                            ? hasCategoryColor
                                              ? adjustBrightness(categoryColor, 20)
                                              : '#E0E7FF'
                                            : isHovered
                                              ? hasCategoryColor
                                                ? adjustBrightness(categoryColor, 10)
                                                : '#F3F4F6'
                                              : categoryColor || '#E5E7EB',
                                          borderColor: isSelected
                                            ? hasCategoryColor
                                              ? adjustBrightness(categoryColor, -30)
                                              : '#818CF8'
                                            : isHovered
                                              ? hasCategoryColor
                                                ? adjustBrightness(categoryColor, -20)
                                                : '#9CA3AF'
                                              : hasCategoryColor
                                                ? adjustBrightness(categoryColor, -15)
                                                : '#D1D5DB',
                                        }}
                                        aria-pressed={isSelected}
                                        onClick={() => {
                                          if (!isSelected && canChangeSelection()) select(log.id);
                                        }}
                                        onMouseEnter={(e) => {
                                          setHoveredEventId(log.id);
                                          setMousePosition({ x: e.clientX, y: e.clientY });
                                        }}
                                        onMouseMove={(e) => {
                                          setMousePosition({ x: e.clientX, y: e.clientY });
                                        }}
                                        onMouseLeave={() => {
                                          setHoveredEventId(null);
                                        }}
                                      >
                                        {/* 尽可能显示文字，CSS truncate 会自动处理溢出 */}
                                        <div className="px-0.5 text-[14px] font-medium text-gray-700 truncate h-full flex items-center whitespace-nowrap overflow-hidden">
                                          {log.app?.split('.')[0] || log.title?.slice(0, 10)}
                                        </div>
                                      </button>
                                    );
                                  })}
                                </div>
                              </div>
                            );
                          })}

                          {/* 浮窗 */}
                          {hoveredEvent && <EventTooltip event={hoveredEvent} position={mousePosition} />}
                        </>
                      );
                    })()}
                  </>
                )}
              </div>
            </>
          )}
        </div>

        {/* Right Column: Inspector Panel */}
        <div
          hidden={!selectedTimeRange && !selectedEvent}
          className="w-[35%] min-w-[320px] h-full bg-white border-l border-gray-200 overflow-y-auto"
          role="region"
          aria-label="所选活动详情"
        >
          {selectedTimeRange ? (
            <div className="p-4 h-full flex flex-col animate-fade-in">
              {/* Header */}
              <div className="flex items-center justify-between mb-4">
                <div className="flex items-center gap-2 text-sm font-medium text-slate-600">
                  <Clock size={15} />
                  时段概览
                </div>
                <button
                  onClick={handleCloseOverview}
                  className="p-1.5 hover:bg-gray-100 rounded-lg transition-colors"
                  title="关闭时段概览"
                  aria-label="关闭时段概览"
                >
                  <X size={16} className="text-gray-400" />
                </button>
              </div>

              <Suspense fallback={<Loader2 className="animate-spin mx-auto" />}>
                <Overview
                  key={currentDate + '-' + selectedTimeRange.startHour}
                  day={currentDate}
                  {...selectedTimeRange}
                  logs={activityLogs}
                  categories={categories}
                  select={select}
                />
              </Suspense>
            </div>
          ) : selectedEvent ? (
            <div className="p-4 xl:p-6 animate-fade-in [overflow-wrap:anywhere]">
              <div className="flex items-center gap-2 mb-1 text-sm font-medium text-slate-600">
                <Monitor size={16} className="shrink-0" />
                <span className="truncate" title={selectedEvent.app}>{selectedEvent.app || '活动详情'}</span>
                <button
                  type="button"
                  aria-label="关闭活动详情"
                  className="ml-auto p-2 rounded-lg text-slate-600 hover:bg-gray-100"
                  onClick={() => { if (canChangeSelection()) select(null); }}
                >
                  <X size={16} />
                </button>
              </div>

              {selectedEvent.title && (
                <h2 className="text-xl font-bold text-slate-900 mb-1 line-clamp-4" title={selectedEvent.title}>
                  {selectedEvent.title}
                </h2>
              )}
              <div className="flex flex-wrap items-center gap-1.5 text-slate-600 font-mono text-sm mb-4">
                <span>{clock(selectedEvent.started_at)}</span>→<span>{clock(selectedEvent.ended_at)}</span>
                <span className="text-slate-300">|</span>
                <span>{formatDuration(selectedEvent.duration)}</span>
              </div>

              {/* Category Editor */}
              <div className="space-y-3">
                {/* Level 1: Category */}
                <div>
                  <label className="block text-xs font-bold text-slate-700 mb-2">主分类</label>
                  <div className="grid grid-cols-3 gap-2">
                    {categories.map((cat) => (
                      <button
                        key={cat.id}
                        aria-pressed={editedCategory === cat.id}
                        onClick={() => handleCategoryChange(cat.id)}
                        className={`px-3 py-2 rounded-lg text-sm font-medium capitalize border transition-all ${
                          editedCategory === cat.id
                            ? 'bg-slate-800 text-white border-slate-800'
                            : 'bg-white border-gray-200 text-slate-600 hover:bg-gray-50'
                        }`}
                      >
                        {cat.name}
                      </button>
                    ))}
                  </div>
                </div>

                {/* Level 2: Sub-category */}
                <div>
                  <label htmlFor="timeline-subcategory" className="block text-xs font-bold text-slate-700 mb-2">子分类</label>
                  <div className="relative">
                    <select
                      disabled={!activeCategoryDef?.subcategories?.length && !editedSubCategory}
                      id="timeline-subcategory"
                      className="w-full appearance-none bg-white border border-gray-200 text-slate-700 rounded-xl px-4 py-3 pr-8 text-sm font-medium focus:outline-none focus:ring-2 focus:ring-blue-100 focus:border-blue-300 transition-shadow cursor-pointer hover:bg-gray-50"
                      value={editedSubCategory || ''}
                      onChange={(e) => setEditedSubCategory(e.target.value || null)}
                    >
                      <option value="">{activeCategoryDef?.subcategories?.length ? '不选子分类' : '暂无子分类'}</option>
                      {activeCategoryDef?.subcategories?.map((sub) => (
                        <option key={sub.id} value={sub.id}>
                          {sub.name}
                        </option>
                      ))}
                    </select>
                    <div className="absolute right-4 top-1/2 -translate-y-1/2 pointer-events-none text-slate-400">
                      <Tag size={16} />
                    </div>
                  </div>
                </div>

                {/* Action Buttons */}
                <div className="sticky bottom-0 z-10 flex flex-wrap gap-2 bg-white py-2">
                  {hasChanges && (
                    <>
                      <button
                        type="button"
                        onClick={() => {
                          setEditedCategory(selectedEvent.category_id || null);
                          setEditedSubCategory(selectedEvent.subcategory_id || null);
                        }}
                        disabled={isSaving}
                        className="flex items-center gap-1.5 rounded-xl bg-slate-100 px-3 py-2 text-sm text-slate-700 hover:bg-slate-200 disabled:opacity-50"
                      >
                        <Undo2 size={16} />
                        撤销修改
                      </button>
                      <button
                        type="button"
                        onClick={() => {
                          edit.reset();
                          setSyncHistory(false);
                          setSyncStart('');
                          setSyncEnd('');
                          setShowSaveDialog(true);
                        }}
                        disabled={isSaving}
                        className="flex flex-1 items-center justify-center gap-1.5 rounded-xl bg-indigo-600 px-3 py-2 text-sm text-white hover:bg-indigo-700 disabled:opacity-50"
                      >
                        <Save size={16} />
                        保存修改
                      </button>
                    </>
                  )}
                  <button
                    type="button"
                    title="删除活动"
                    aria-label="删除活动"
                    disabled={isSaving}
                    onClick={() => {
                      edit.reset();
                      setDeleting(selectedEvent.id);
                    }}
                    className="flex items-center justify-center gap-1 rounded-xl text-red-700 hover:bg-red-50 px-3 py-2 text-sm font-medium disabled:opacity-50"
                  >
                    <Trash2 size={16} />
                    {!hasChanges && '删除活动'}
                  </button>
                </div>

                {!pending && edit.error && (
                  <p role="alert" className="text-red-600 text-sm">
                    {message(edit.error)}
                  </p>
                )}
                {selectedEvent.app_description && (
                  <section className="text-sm text-slate-700">
                    <h3 className="mb-1 font-semibold">应用说明</h3>
                    <p>{selectedEvent.app_description}</p>
                  </section>
                )}
              </div>
            </div>
          ) : null}
        </div>
      </div>

      {showSaveDialog && selectedEvent && editedCategory && (
        <Dialog
          title="修改 1 条活动"
          action="保存修改"
          busy={isSaving}
          error={edit.error}
          disabled={syncInvalid}
          onCancel={() => {
            setShowSaveDialog(false);
            edit.reset();
          }}
          onConfirm={handleSaveCategory}
        >
          <p className="font-semibold">
            {selectedEvent.app} · {selectedEvent.title || '按应用匹配'}
          </p>
          <p>
            目标分类：
            <span className="font-semibold text-slate-800">
              {activeCategoryDef?.name || ''}
              {editedSubCategory
                ? ` / ${activeCategoryDef?.subcategories?.find((s) => s.id === editedSubCategory)?.name || ''}`
                : ''}
            </span>
          </p>
          <label className="flex gap-2 items-center">
            <input
              type="checkbox"
              checked={syncHistory}
              onChange={(e) => setSyncHistory(e.target.checked)}
            />
            同步同类历史活动分类
          </label>
          {syncHistory && (
            <div className="space-y-2">
              <div className="flex gap-2">
                <label className="flex-1 text-xs text-slate-500">
                  开始日期（可选）
                  <input
                    type="date"
                    aria-label="同步开始日期"
                    className="mt-1 w-full px-3 py-2 border border-gray-200 rounded-lg text-sm text-slate-700"
                    value={syncStart}
                    onChange={(e) => setSyncStart(e.target.value)}
                  />
                </label>
                <label className="flex-1 text-xs text-slate-500">
                  结束日期（可选）
                  <input
                    type="date"
                    aria-label="同步结束日期"
                    className="mt-1 w-full px-3 py-2 border border-gray-200 rounded-lg text-sm text-slate-700"
                    value={syncEnd}
                    onChange={(e) => setSyncEnd(e.target.value)}
                  />
                </label>
              </div>
              <p className="text-xs text-slate-400">
                留空表示全部历史；单用途按应用匹配，多用途按应用和标题匹配。
              </p>
              {syncInvalid && (
                <p role="alert" className="text-xs text-red-600">
                  结束日期不能早于开始日期。
                </p>
              )}
            </div>
          )}
        </Dialog>
      )}

      {pending && (
        <Dialog
          title="删除这条活动？"
          danger
          action="确认删除"
          busy={isSaving}
          error={edit.error}
          onCancel={() => {
            setDeleting(null);
            edit.reset();
          }}
          onConfirm={() =>
            edit.mutate(
              { kind: 'remove', data: { ids: [pending.id] } },
              {
                onSuccess: () => {
                  setDeleting(null);
                  select(null);
                  setHoveredEventId(null);
                },
              },
            )
          }
        >
          <p className="font-semibold">
            {pending.app} · {pending.title}
          </p>
          <p>
            {new Date(pending.started_at).toLocaleString('zh-CN')} →{' '}
            {new Date(pending.ended_at).toLocaleString('zh-CN')}
          </p>
          <p>仅删除这条活动及其分类结果，保留其他记录和分类映射。此操作无法撤销。</p>
        </Dialog>
      )}
      {blockModal && (
        <TimeBlockModal
          key={
            blockModal.mode === 'edit'
              ? blockModal.block.id
              : `create-${blockModal.initial.startClock}-${blockModal.initial.endClock}-${blockModal.initial.endSeconds ?? 0}`
          }
          mode={blockModal.mode}
          day={currentDate}
          initial={blockModal.initial}
          busy={timeBlockMutation.isPending}
          error={timeBlockMutation.error ? (message(timeBlockMutation.error) ?? '保存失败') : null}
          onCancel={() => {
            setBlockModal(null);
            timeBlockMutation.reset();
          }}
          onSubmit={handleSaveTimeBlock}
          onDelete={blockModal.mode === 'edit' ? handleDeleteTimeBlock : undefined}
        />
      )}
    </div>
  );
};

export default Timeline;
