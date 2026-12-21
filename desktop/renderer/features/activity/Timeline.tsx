import React, { useState, useEffect, useRef, useCallback, useLayoutEffect, useMemo } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  Calendar,
  Smartphone,
  Monitor,
  AlertCircle,
  Clock,
  Tag,
  Loader2,
  X,
  Save,
  Undo2,
  Trash2,
  Plus,
} from 'lucide-react';

import type { TimeBlockDto } from '@bridge/timeBlocks';
import { useFollowTodayDate } from '@renderer/shared/time';
import { Dialog } from './Dialog';
import { TimeBlockModal, type TimeBlockDraftValue } from './TimeBlockModal';
import {
  TIME_BLOCK_PALETTE,
  dayClockToUtcIso,
  layoutTimeBlocksForDay,
  minutesToClock,
  resolveTimeBlockSwatch,
  utcIsoToDayClock,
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
const Timeline: React.FC<{ initialDay?: string }> = ({ initialDay }) => {
  // === 日期状态 ===
  const [currentDate, setCurrentDate] = useFollowTodayDate(initialDay);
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
  const [dragSelection, setDragSelection] = useState<{ startMin: number; currentMin: number } | null>(
    null,
  );
  const gridRef = useRef<HTMLDivElement>(null);
  const dragRef = useRef<{ startMin: number; currentMin: number; moved: boolean } | null>(null);
  const activityLogs = useMemo(() => query.data?.map(asLog) ?? [], [query.data]);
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
    if (e.target.value) setCurrentDate(e.target.value);
  };
  const handleCalendarClick = () => dateInputRef.current?.showPicker();
  useEffect(() => {
    setSelectedEventId(null);
    setSelectedTimeRange(null);
    setHoveredEventId(null);
  }, [currentDate, thumbnailConfig.hourGranularity]);
  const openCreateBlockModal = useCallback((startMin: number, endMin: number) => {
    timeBlockMutation.reset();
    const clampedStart = Math.max(0, Math.min(23 * 60 + 45, startMin));
    const clampedEnd = Math.max(clampedStart + 15, Math.min(23 * 60 + 59, endMin));
    setBlockModal({
      mode: 'create',
      initial: {
        content: '',
        startClock: minutesToClock(clampedStart),
        endClock: minutesToClock(clampedEnd),
        color: TIME_BLOCK_PALETTE[0]!.fill,
      },
    });
  }, [timeBlockMutation]);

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
          color: block.color,
        },
      });
    },
    [currentDate, timeBlockMutation],
  );

  const yToSnappedMinutes = useCallback(
    (clientY: number) => {
      const grid = gridRef.current;
      if (!grid) return 540;
      const rect = grid.getBoundingClientRect();
      const relY = Math.max(0, Math.min(rect.height, clientY - rect.top));
      const rawMins = (relY / hourHeight) * 60;
      return Math.max(0, Math.min(24 * 60, Math.round(rawMins / 15) * 15));
    },
    [hourHeight],
  );

  const handleRailPointerDown = (e: React.PointerEvent<HTMLDivElement>) => {
    if (e.button !== 0) return;
    e.currentTarget.setPointerCapture?.(e.pointerId);
    const startMin = yToSnappedMinutes(e.clientY);
    dragRef.current = { startMin, currentMin: Math.min(1440, startMin + 60), moved: false };
    setDragSelection({ startMin, currentMin: startMin });
  };

  const handleRailPointerMove = (e: React.PointerEvent<HTMLDivElement>) => {
    const active = dragRef.current;
    if (!active) return;
    const nextMin = yToSnappedMinutes(e.clientY);
    if (Math.abs(nextMin - active.startMin) >= 15) {
      active.moved = true;
    }
    active.currentMin = nextMin;
    setDragSelection({ startMin: active.startMin, currentMin: nextMin });
  };

  const handleRailPointerUp = (e: React.PointerEvent<HTMLDivElement>) => {
    const active = dragRef.current;
    if (!active) return;
    e.currentTarget.releasePointerCapture?.(e.pointerId);
    dragRef.current = null;
    setDragSelection(null);
    if (active.moved) {
      const s = Math.min(active.startMin, active.currentMin);
      const en = Math.max(active.startMin, active.currentMin);
      openCreateBlockModal(s, en > s ? en : s + 60);
    } else {
      const hourStart = Math.floor(active.startMin / 60) * 60;
      openCreateBlockModal(hourStart, Math.min(23 * 60 + 59, hourStart + 60));
    }
  };

  const handleRailPointerCancel = () => {
    dragRef.current = null;
    setDragSelection(null);
  };

  const handleSaveTimeBlock = (draft: TimeBlockDraftValue) => {
    if (!blockModal) return;
    const started_at = dayClockToUtcIso(currentDate, draft.startClock);
    const ended_at = dayClockToUtcIso(currentDate, draft.endClock);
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
    setCurrentDate(formatDateToYYYYMMDD(date));
  };

  const handleNextDay = () => {
    const date = parseLocalDate(currentDate);
    date.setDate(date.getDate() + 1);
    setCurrentDate(formatDateToYYYYMMDD(date));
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

  const handleCategoryChange = (categoryId: string) => {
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
      <div className="flex-shrink-0 bg-white border-b border-gray-200 px-6 py-4 flex flex-wrap justify-between items-center gap-4 z-20 sticky top-0">
        <div className="flex items-center gap-4">
          {/* 日期导航 */}
          <div className="flex items-center gap-2 bg-gray-50 p-1 rounded-lg border border-gray-200 relative">
            <button
              onClick={handlePrevDay}
              className="p-1.5 hover:bg-white rounded-md shadow-sm transition-all z-10"
            >
              <ChevronLeft size={16} className="text-gray-500" />
            </button>
            <div
              className="flex items-center gap-2 px-2 relative cursor-pointer"
              onClick={handleCalendarClick}
            >
              <input
                ref={dateInputRef}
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
              className="p-1.5 hover:bg-white rounded-md shadow-sm transition-all z-10"
            >
              <ChevronRight size={16} className="text-gray-500" />
            </button>
          </div>
          <button
            type="button"
            onClick={() => openCreateBlockModal(9 * 60, 10 * 60)}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-indigo-500 text-white text-xs font-semibold hover:bg-indigo-600 shadow-sm transition-colors"
          >
            <Plus size={14} />
            新建时段记录
          </button>
        </div>

        {/* 缩放控制 */}
        <div className="flex items-center gap-2 bg-gray-100 px-3 py-1.5 rounded-lg">
          <span className="text-xs font-medium text-gray-600">缩放</span>
          <span className="text-xs font-bold text-gray-800 min-w-[3rem] text-center">{zoomPercentage}%</span>
          <button
            onClick={() => setHourHeight(DEFAULT_HOUR_HEIGHT)}
            className="text-xs text-indigo-600 hover:text-indigo-800 font-medium px-2 py-0.5 hover:bg-indigo-50 rounded transition-colors"
            title="重置缩放"
          >
            重置
          </button>
          <span className="text-[10px] text-gray-400 hidden md:inline">Ctrl+滚轮缩放</span>
        </div>

        {/* 时间过滤器 - 仅在非缩略图模式下显示 */}
        {!thumbnailConfig.enabled && (
          <div className="flex items-center gap-2 bg-gray-50 px-3 py-1.5 rounded-lg border border-gray-200">
            <span className="text-xs font-medium text-gray-600">过滤</span>
            <input
              type="number"
              min={0}
              value={minDurationFilter}
              onChange={(e) => {
                setMinDurationFilter(Math.max(0, Number(e.target.value)));
                select(null);
              }}
              className="w-16 text-xs border rounded px-2 py-1 text-center"
              placeholder="0"
            />
            <span className="text-xs text-gray-500">分钟以下</span>
          </div>
        )}

        {/* Thumbnail Controls */}
        <div className="flex items-center gap-3 ml-auto">
          {thumbnailConfig.enabled && (
            <>
              {/* 时间粒度 */}
              <select
                value={thumbnailConfig.hourGranularity}
                onChange={(e) =>
                  setThumbnailConfig((prev) => ({
                    ...prev,
                    hourGranularity: Number(e.target.value),
                  }))
                }
                className="text-xs border rounded px-2 py-1 bg-white"
              >
                <option value={1}>1小时</option>
                <option value={2}>2小时</option>
                <option value={3}>3小时</option>
                <option value={4}>4小时</option>
                <option value={6}>6小时</option>
              </select>

              {/* 分类级别 */}
              <select
                value={thumbnailConfig.categoryLevel}
                onChange={(e) =>
                  setThumbnailConfig((prev) => ({
                    ...prev,
                    categoryLevel: e.target.value as ThumbnailConfig['categoryLevel'],
                  }))
                }
                className="text-xs border rounded px-2 py-1 bg-white"
              >
                <option value="main">主分类</option>
                <option value="sub">子分类</option>
              </select>

              {/* 显示数量 */}
              <div className="flex items-center gap-1">
                <span className="text-[10px] text-gray-500">显示前</span>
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
                  className="w-12 text-xs border rounded px-1 py-1 text-center"
                  aria-label="显示分类数量"
                />
                <span className="text-[10px] text-gray-500">项</span>
              </div>
            </>
          )}

          {/* Toggle Switch */}
          <label className="flex items-center gap-2 cursor-pointer">
            <span className="text-xs font-medium text-gray-700">缩略图</span>
            <div className="relative">
              <input
                type="checkbox"
                checked={thumbnailConfig.enabled}
                onChange={(e) => {
                  // 切换模式时清除所有选中状态
                  setSelectedEventId(null);
                  setSelectedTimeRange(null);

                  setThumbnailConfig((prev) => ({
                    ...prev,
                    enabled: e.target.checked,
                  }));
                }}
                className="sr-only peer"
              />
              <div className="w-11 h-6 bg-gray-200 peer-focus:outline-none peer-focus:ring-2 peer-focus:ring-indigo-300 rounded-full peer peer-checked:after:translate-x-full peer-checked:after:border-white after:content-[''] after:absolute after:top-[2px] after:left-[2px] after:bg-white after:border-gray-300 after:border after:rounded-full after:h-5 after:w-5 after:transition-all peer-checked:bg-indigo-500"></div>
            </div>
          </label>
        </div>
      </div>

      {/* Main Content Area */}
      <div className="flex flex-1 overflow-hidden">
        {/* Left Column: Vertical Timeline Feed */}
        <div
          ref={timelineContainerRef}
          className="flex-1 min-w-0 h-full overflow-y-auto relative bg-[#FAFAFA]"
        >
          {query.isPending || categoryQuery.isPending ? (
            <div className="p-10 flex justify-center">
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
              <div ref={gridRef} className="relative " style={{ height: `${24 * HOUR_HEIGHT}px` }}>
                {/* Time Ruler - 时间刻度区域 */}
                <div className="absolute left-0 top-0 bottom-0 w-16 border-r border-dashed border-gray-200 bg-white z-10">
                  {majorTicks.map((t) => (
                    <div
                      key={t}
                      className="absolute w-full flex justify-end pr-2 text-[10px] font-mono font-medium text-gray-400"
                      style={{ top: `${t * HOUR_HEIGHT - 6}px` }}
                    >
                      {formatTime(t)}
                    </div>
                  ))}
                </div>
                {/* 左侧时段记录轨道（点击或拖拽拉选时段，色带铺底） */}
                <div
                  data-testid="time-blocks-rail"
                  title="点击或按住上下拖拽以新建时段记录"
                  onPointerDown={handleRailPointerDown}
                  onPointerMove={handleRailPointerMove}
                  onPointerUp={handleRailPointerUp}
                  onPointerCancel={handleRailPointerCancel}
                  className="absolute left-16 top-0 bottom-0 w-24 xl:w-28 bg-white/60 border-r border-dashed border-gray-200/80 z-[2] cursor-crosshair select-none"
                />
                {/* 时段记录柔和底色带（铺于电脑活动层之后） */}
                {positionedBlocks.map(({ block, startHour, endHour }) => {
                  const swatch = resolveTimeBlockSwatch(block.color);
                  return (
                    <div
                      key={`wash-${block.id}`}
                      aria-hidden
                      className="absolute left-16 right-3 xl:right-[84px] rounded-md pointer-events-none z-0"
                      style={{
                        top: `${startHour * HOUR_HEIGHT}px`,
                        height: `${Math.max(18, (endHour - startHour) * HOUR_HEIGHT)}px`,
                        backgroundColor: swatch.fill,
                        opacity: 0.34,
                      }}
                    />
                  );
                })}
                {/* 左侧时段记录交互卡片（支持重叠自动并排） */}
                <div className="absolute left-16 top-0 bottom-0 w-24 xl:w-28 pointer-events-none z-[4]">
                  {positionedBlocks.map(({ block, startHour, endHour, lane, laneCount }) => {
                    const swatch = resolveTimeBlockSwatch(block.color);
                    const topPx = startHour * HOUR_HEIGHT;
                    const heightPx = Math.max(24, (endHour - startHour) * HOUR_HEIGHT);
                    const widthPct = 100 / laneCount;
                    return (
                      <button
                        key={block.id}
                        type="button"
                        onClick={(e) => {
                          e.stopPropagation();
                          openEditBlockModal(block);
                        }}
                        title={`${block.content} (${utcIsoToDayClock(block.started_at, currentDate, false)}–${utcIsoToDayClock(block.ended_at, currentDate, true)})`}
                        aria-label={`时段记录 ${block.content}`}
                        className="pointer-events-auto absolute rounded-md px-1.5 py-1 text-left overflow-hidden shadow-xs hover:brightness-95 transition-all flex flex-col justify-start"
                        style={{
                          top: `${topPx + 1}px`,
                          height: `${heightPx - 2}px`,
                          left: `calc(${lane * widthPct}% + 2px)`,
                          width: `calc(${widthPct}% - 4px)`,
                          backgroundColor: swatch.fill,
                          borderLeft: `3px solid ${swatch.accent}`,
                          color: swatch.ink,
                        }}
                      >
                        <span className="text-[11px] font-semibold leading-tight line-clamp-2 break-words">
                          {block.content}
                        </span>
                        {heightPx >= 40 && (
                          <span className="text-[9px] font-mono opacity-80 truncate mt-0.5">
                            {utcIsoToDayClock(block.started_at, currentDate, false)}–
                            {utcIsoToDayClock(block.ended_at, currentDate, true)}
                          </span>
                        )}
                      </button>
                    );
                  })}
                  {dragSelection && (
                    <div
                      aria-hidden
                      className="absolute left-1 right-1 rounded-md border-2 border-dashed border-indigo-500 bg-indigo-500/15 flex items-start justify-center pt-1"
                      style={{
                        top: `${(Math.min(dragSelection.startMin, dragSelection.currentMin) / 60) * HOUR_HEIGHT}px`,
                        height: `${Math.max(24, (Math.max(15, Math.abs(dragSelection.currentMin - dragSelection.startMin)) / 60) * HOUR_HEIGHT)}px`,
                      }}
                    >
                      <span className="px-1.5 py-0.5 rounded bg-indigo-600 text-white text-[9px] font-mono font-semibold">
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
                </div>
                {/* Major Grid Lines */}
                {majorTicks.map((t) => (
                  <div
                    key={`major-${t}`}
                    className="absolute left-16 right-3 xl:right-[84px] border-t border-gray-200 pointer-events-none"
                    style={{ top: `${t * HOUR_HEIGHT}px` }}
                  />
                ))}

                {/* Minor Grid Lines */}
                {minorTicks.map((t) => (
                  <div
                    key={`minor-${t}`}
                    className="absolute left-16 right-3 xl:right-[84px] border-t border-gray-100 pointer-events-none"
                    style={{ top: `${t * HOUR_HEIGHT}px` }}
                  />
                ))}

                {/* === 条件渲染：缩略图 OR 事件详情 === */}
                {thumbnailConfig.enabled ? (
                  /* 缩略图视图 */
                  <div className="absolute left-40 right-3 xl:left-44 xl:right-[84px] top-0 bottom-0 z-[1]">
                    {thumbnailData.map((block) => (
                      <ThumbnailBlock
                        key={block.start_hour}
                        blockData={block}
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
                    {!activityLogs.some((log) => log.duration >= minDurationFilter * 60) && (
                      <div className="sticky top-1/3 text-center text-slate-400 text-sm p-5">
                        <Monitor className="mx-auto mb-2" />
                        {activityLogs.length ? '没有符合时长过滤条件的活动' : '该日期暂无活动记录'}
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
                                className="absolute left-40 right-3 xl:left-44 xl:right-[84px]"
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
                                        className={`absolute top-1 bottom-1 rounded border cursor-pointer transition-all overflow-hidden ${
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
                                        onClick={() => select(log.id)}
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
        <div className="flex w-[35%] min-w-[320px] h-full bg-white border-l border-gray-200 flex-col overflow-y-auto">
          {selectedTimeRange ? (
            <div className="p-4 h-full flex flex-col animate-fade-in">
              {/* Header */}
              <div className="flex items-center justify-between mb-4">
                <div className="flex items-center gap-2 text-xs font-bold text-gray-400 uppercase tracking-widest">
                  <Clock size={14} />
                  {formatTime(selectedTimeRange.startHour)} - {formatTime(selectedTimeRange.endHour)}
                </div>
                <button
                  onClick={handleCloseOverview}
                  className="p-1.5 hover:bg-gray-100 rounded-lg transition-colors"
                  title="关闭"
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
            <div className="p-5 xl:p-8 animate-fade-in [overflow-wrap:anywhere]">
              <div className="flex items-center gap-2 mb-6 text-xs font-bold text-gray-400 uppercase tracking-widest">
                <Clock size={14} />
                活动详情
              </div>

              <h2 className="text-2xl font-bold text-slate-900 mb-2 line-clamp-4" title={selectedEvent.title}>
                {selectedEvent.title || selectedEvent.app}
              </h2>
              <div className="flex items-center gap-2 text-slate-500 font-mono text-sm mb-8">
                <span>{clock(selectedEvent.started_at)}</span>→<span>{clock(selectedEvent.ended_at)}</span>
                <span className="text-slate-300">|</span>
                <span>{formatDuration(selectedEvent.duration)}</span>
              </div>

              {/* Category Editor */}
              <div className="space-y-6">
                {/* Level 1: Category */}
                <div>
                  <label className="block text-xs font-bold text-slate-700 mb-2">主分类</label>
                  <div className="grid grid-cols-3 gap-2">
                    {categories.map((cat) => (
                      <button
                        key={cat.id}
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
                  <label className="block text-xs font-bold text-slate-700 mb-2">子分类</label>
                  <div className="relative">
                    <select
                      className="w-full appearance-none bg-white border border-gray-200 text-slate-700 rounded-xl px-4 py-3 pr-8 text-sm font-medium focus:outline-none focus:ring-2 focus:ring-blue-100 focus:border-blue-300 transition-shadow cursor-pointer hover:bg-gray-50"
                      value={editedSubCategory || ''}
                      onChange={(e) => setEditedSubCategory(e.target.value || null)}
                    >
                      <option value="">选择子分类…</option>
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
                  <p className="text-[10px] text-slate-400 mt-2 font-medium">
                    所属主分类：
                    <span className="text-slate-600 font-bold">{activeCategoryDef?.name || '未选择'}</span>
                  </p>
                </div>

                {/* Action Buttons */}
                <div className="flex gap-2 flex-wrap">
                  <button
                    onClick={() => {
                      if (selectedEvent) {
                        setEditedCategory(selectedEvent.category_id || null);
                        setEditedSubCategory(selectedEvent.subcategory_id || null);
                      }
                    }}
                    disabled={!hasChanges || isSaving}
                    className={`flex items-center justify-center gap-2 px-3 py-3 rounded-xl font-medium transition-all ${
                      hasChanges
                        ? 'bg-gray-200 text-gray-700 hover:bg-gray-300 cursor-pointer'
                        : 'bg-gray-100 text-gray-400 cursor-not-allowed'
                    }`}
                    title="撤销修改"
                  >
                    <Undo2 size={16} />
                  </button>
                  <button
                    onClick={() => {
                      edit.reset();
                      setSyncHistory(false);
                      setSyncStart('');
                      setSyncEnd('');
                      setShowSaveDialog(true);
                    }}
                    disabled={!hasChanges || isSaving}
                    className={`flex-1 flex items-center justify-center gap-2 px-3 py-3 rounded-xl font-medium transition-all ${
                      hasChanges
                        ? 'bg-blue-600 text-white hover:bg-blue-700 cursor-pointer'
                        : 'bg-gray-100 text-gray-400 cursor-not-allowed'
                    }`}
                  >
                    <Save size={16} />
                    {hasChanges ? '保存修改' : '无修改'}
                  </button>

                  <button
                    type="button"
                    disabled={isSaving}
                    onClick={() => {
                      edit.reset();
                      setDeleting(selectedEvent.id);
                    }}
                    className="flex items-center justify-center gap-1 rounded-xl border border-red-200 text-red-600 hover:bg-red-50 px-3 py-3 text-sm font-medium disabled:opacity-50"
                  >
                    <Trash2 size={16} />
                    删除活动
                  </button>
                </div>

                {!pending && edit.error && (
                  <p role="alert" className="text-red-600 text-sm">
                    {message(edit.error)}
                  </p>
                )}
                {/* Description */}
                <div>
                  <label className="block text-xs font-bold text-slate-700 mb-2">应用说明</label>
                  <div className="p-4 bg-gray-50 rounded-xl border border-gray-100 space-y-2 text-sm">
                    <div className="flex">
                      <span className="text-slate-500 font-mono">{selectedEvent.app}：</span>
                      <span className="text-slate-700 ml-1">{selectedEvent.app_description || '无'}</span>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          ) : (
            <div className="p-8 h-full flex flex-col items-center justify-center text-center text-slate-400">
              <div className="w-16 h-16 bg-gray-50 rounded-full flex items-center justify-center mb-4">
                <Smartphone size={24} className="text-gray-300" />
              </div>
              <h3 className="text-slate-900 font-bold mb-1">尚未选择时段</h3>
              <p className="text-sm max-w-[200px]">
                {thumbnailConfig.enabled
                  ? '点击左侧缩略图查看时间段概览，或切换到详情视图编辑事件。'
                  : '点击左侧活动块查看详情或修改分类。'}
              </p>
            </div>
          )}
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
