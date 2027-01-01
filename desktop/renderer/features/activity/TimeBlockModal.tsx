import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Clock, FileText, Save, Trash2, X } from 'lucide-react';
import type { TimeBlockDto } from '@bridge/timeBlocks';
import { TIME_BLOCK_PALETTE, dayClockToUtcIso } from './timeBlockModel';

export interface TimeBlockDraftValue {
  content: string;
  startDay: string;
  endDay: string;
  originalStart?: string;
  originalEnd?: string;
  startClock: string;
  endClock: string;
  startSeconds?: number;
  endSeconds?: number;
  color: string;
}

interface TimeBlockModalProps {
  mode: 'create' | 'edit';
  initial: TimeBlockDraftValue;
  busy: boolean;
  error: string | null;
  onCancel: () => void;
  onSubmit: (value: Pick<TimeBlockDto, 'content' | 'started_at' | 'ended_at' | 'color'>) => void;
  onDelete?: () => void;
}

export const TimeBlockModal: React.FC<TimeBlockModalProps> = ({
  mode,
  initial,
  busy,
  error,
  onCancel,
  onSubmit,
  onDelete,
}) => {
  const [content, setContent] = useState(initial.content);
  const showDates = initial.startDay !== initial.endDay;
  const [startDay, setStartDay] = useState(initial.startDay);
  const [endDay, setEndDay] = useState(initial.endDay);
  const [startClock, setStartClock] = useState(initial.startClock);
  const [endClock, setEndClock] = useState(initial.endClock);
  const [startSeconds, setStartSeconds] = useState(initial.startSeconds ?? 0);
  const [endSeconds, setEndSeconds] = useState(initial.endSeconds ?? 0);
  const [color, setColor] = useState(initial.color);
  const [localError, setLocalError] = useState<string | null>(null);
  const [confirmDelete, setConfirmDelete] = useState(false);

  const startChanged = startDay !== initial.startDay || startClock !== initial.startClock ||
    startSeconds !== (initial.startSeconds ?? 0);
  const endChanged = endDay !== initial.endDay || endClock !== initial.endClock ||
    endSeconds !== (initial.endSeconds ?? 0);
  const dirty = startChanged || endChanged || content !== initial.content || color !== initial.color;
  const canClose = useCallback(
    () => !busy && (!dirty || window.confirm('放弃未保存的时段修改？')),
    [busy, dirty],
  );
  const requestClose = useCallback(() => {
    if (canClose()) onCancel();
  }, [canClose, onCancel]);

  const inputRef = useRef<HTMLInputElement>(null);
  const formRef = useRef<HTMLFormElement>(null);

  const dialogRef = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = dialogRef.current!;
    dialog.showModal();
    inputRef.current?.focus();
    return () => dialog.close();
  }, []);

  useEffect(() => {
    const guard = (event: Event) => {
      if (!canClose()) event.preventDefault();
    };
    window.addEventListener('lifeprism-before-navigation', guard);
    return () => window.removeEventListener('lifeprism-before-navigation', guard);
  }, [canClose]);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.defaultPrevented) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        if (confirmDelete) setConfirmDelete(false);
        else requestClose();
      }
      if (e.key === 'Enter' && (e.ctrlKey || e.metaKey) && !busy) {
        e.preventDefault();
        formRef.current?.requestSubmit();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [busy, confirmDelete, requestClose]);

  const displayError = localError ?? error;

  const handleSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    const trimmed = content.trim();
    if (!trimmed) {
      setLocalError('请输入时段记录内容');
      inputRef.current?.focus();
      return;
    }
    if (trimmed.length > 200) {
      setLocalError('内容不能超过 200 个字符');
      return;
    }
    if (!startDay || !endDay || !startClock || !endClock) {
      setLocalError('请填写完整的起止时间');
      return;
    }
    // Preserve exact source timestamps, including microseconds and repeated local hours.
    const start = !startChanged && initial.originalStart
      ? initial.originalStart : dayClockToUtcIso(startDay, startClock, startSeconds);
    const end = !endChanged && initial.originalEnd
      ? initial.originalEnd : dayClockToUtcIso(endDay, endClock, endSeconds);
    if (!start || !end || ((mode === 'create' || startChanged || endChanged) && Date.parse(end) <= Date.parse(start))) {
      setLocalError('结束时间必须晚于开始时间');
      return;
    }
    onSubmit({ content: trimmed, started_at: start, ended_at: end, color: color.toLowerCase() });
  };

  return (
    <dialog
      ref={dialogRef}
      aria-label={mode === 'create' ? '新建时段记录' : '编辑时段记录'}
      aria-modal="true"
      className="m-auto max-w-[90vw] max-h-[calc(100dvh-2rem)] overflow-y-auto rounded-xl border-0 bg-white p-0 shadow-2xl backdrop:bg-black/20"
      onCancel={(e) => {
        e.preventDefault();
        if (confirmDelete) setConfirmDelete(false);
        else requestClose();
      }}
      onClick={(e) => { if (e.target === e.currentTarget) requestClose(); }}
    >
      <div className="w-[380px] max-w-[90vw] animate-fade-in">
        {/* 标题栏 */}
        <div className="flex items-center justify-between px-4 py-3 bg-gradient-to-r from-indigo-50 to-purple-50 border-b border-gray-100">
          <div className="flex items-center gap-2">
            <FileText size={16} className="text-indigo-500" />
            <span className="text-sm font-bold text-gray-800">
              {mode === 'create' ? '新建时段记录' : '编辑时段记录'}
            </span>
          </div>
          <button
            type="button"
            disabled={busy}
            onClick={requestClose}
            aria-label="关闭"
            className="p-1.5 hover:bg-white/80 rounded-lg transition-colors disabled:opacity-50"
          >
            <X size={16} className="text-gray-400" />
          </button>
        </div>

        <form ref={formRef} onSubmit={handleSubmit}>
          {/* 表单内容（精简三字段：内容 / 时间 / 颜色） */}
          <div className="p-4 space-y-4">
            {/* 内容输入 */}
            <div>
              <label
                htmlFor="time-block-content"
                className="flex items-center gap-1.5 text-xs font-bold text-gray-600 mb-2"
              >
                <FileText size={12} />
                内容
              </label>
              <input
                ref={inputRef}
                id="time-block-content"
                type="text"
                maxLength={200}
                value={content}
                onChange={(e) => {
                  setContent(e.target.value);
                  setLocalError(null);
                }}
                aria-label="时段内容"
                placeholder="输入活动描述..."
                className="w-full px-3 py-2.5 text-sm border border-gray-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-indigo-100 focus:border-indigo-300 placeholder:text-gray-400 transition-all"
              />
            </div>

            {/* 时间选择 */}
            <div>
              <div className="flex items-center justify-between mb-2">
                <label className="flex items-center gap-1.5 text-xs font-bold text-gray-600">
                  <Clock size={12} />
                  时间
                </label>
                {!showDates && <span className="text-xs tabular-nums text-gray-500">{startDay}</span>}
              </div>
              {showDates && (
                <div className="mb-2 grid grid-cols-[1fr_1rem_1fr] items-center gap-2">
                  <input
                    aria-label="开始日期"
                    type="date"
                    value={startDay}
                    onChange={(e) => { setStartDay(e.target.value); setLocalError(null); }}
                    className="min-w-0 rounded-lg border border-gray-200 px-2 py-2 text-sm focus:ring-2 focus:ring-indigo-200"
                  />
                  <span aria-hidden="true" />
                  <input
                    aria-label="结束日期"
                    type="date"
                    value={endDay}
                    onChange={(e) => { setEndDay(e.target.value); setLocalError(null); }}
                    className="min-w-0 rounded-lg border border-gray-200 px-2 py-2 text-sm focus:ring-2 focus:ring-indigo-200"
                  />
                </div>
              )}
              <div className="grid grid-cols-[1fr_1rem_1fr] items-center gap-2">
                <input
                  type="time"
                  aria-label="开始时间"
                  value={startClock}
                  onChange={(e) => {
                    setStartClock(e.target.value);
                    setStartSeconds(0);
                    setLocalError(null);
                  }}
                  className="min-w-0 px-3 py-2 text-sm border border-gray-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-indigo-100 focus:border-indigo-300"
                />
                <span className="text-gray-400">→</span>
                <input
                  type="time"
                  aria-label="结束时间"
                  value={endClock}
                  onChange={(e) => {
                    setEndClock(e.target.value);
                    setEndSeconds(0);
                    setLocalError(null);
                  }}
                  className="min-w-0 px-3 py-2 text-sm border border-gray-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-indigo-100 focus:border-indigo-300"
                />
              </div>
            </div>

            {/* 颜色选择 */}
            <div>
              <label className="flex items-center gap-1.5 text-xs font-bold text-gray-600 mb-2">
                <span
                  className="w-3 h-3 rounded-full border border-gray-300 inline-block"
                  style={{ backgroundColor: color }}
                />
                颜色
              </label>
              <div className="flex flex-wrap gap-1.5">
                {TIME_BLOCK_PALETTE.map((swatch) => {
                  const selected = swatch.fill === color.toLowerCase();
                  return (
                    <button
                      key={swatch.id}
                      type="button"
                      aria-label={`颜色 ${swatch.name}`}
                      aria-pressed={selected}
                      title={swatch.name}
                      onClick={() => setColor(swatch.fill)}
                      className={`w-6 h-6 rounded-md border-2 transition-all cursor-pointer ${
                        selected
                          ? 'border-gray-600 scale-110 shadow-md'
                          : 'border-transparent hover:scale-105'
                      }`}
                      style={{ backgroundColor: swatch.fill }}
                    />
                  );
                })}
              </div>
            </div>

            {displayError && (
              <p
                role="alert"
                className="rounded-lg bg-red-50 border border-red-100 px-3 py-2 text-xs text-red-600 font-medium"
              >
                {displayError}
              </p>
            )}
          </div>

          {/* 操作按钮 */}
          <div className="flex items-center justify-between px-4 py-3 bg-gray-50 border-t border-gray-100">
            <div>
              {mode === 'edit' &&
                onDelete &&
                (confirmDelete ? (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={onDelete}
                    className="flex items-center gap-1.5 px-3 py-2 text-xs font-medium bg-red-600 text-white hover:bg-red-700 rounded-lg transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <Trash2 size={14} />
                    确认删除
                  </button>
                ) : (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => setConfirmDelete(true)}
                    className="flex items-center gap-1.5 px-3 py-2 text-xs font-medium text-red-600 hover:bg-red-50 rounded-lg transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <Trash2 size={14} />
                    删除
                  </button>
                ))}
            </div>

            <div className="flex items-center gap-2">
              <button
                type="button"
                disabled={busy}
                onClick={requestClose}
                className="px-4 py-2 text-xs font-medium text-gray-600 hover:bg-gray-100 rounded-lg transition-colors disabled:opacity-50"
              >
                取消
              </button>
              <button
                type="submit"
                disabled={busy || !content.trim()}
                className="flex items-center gap-1.5 px-4 py-2 text-xs font-medium bg-indigo-500 text-white rounded-lg hover:bg-indigo-600 transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
              >
                <Save size={14} />
                {busy ? '保存中...' : '保存'}
              </button>
            </div>
          </div>
        </form>
      </div>
    </dialog>
  );
};
