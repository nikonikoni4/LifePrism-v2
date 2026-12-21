import React, { useEffect, useState } from 'react';
import { Clock, FileText, Palette, Save, Trash2, X } from 'lucide-react';
import {
  TIME_BLOCK_PALETTE,
  clockToMinutes,
  minutesToClock,
  resolveTimeBlockSwatch,
} from './timeBlockModel';
import { formatDuration } from './data';

export interface TimeBlockDraftValue {
  content: string;
  startClock: string;
  endClock: string;
  color: string;
}

interface TimeBlockModalProps {
  mode: 'create' | 'edit';
  day: string;
  initial: TimeBlockDraftValue;
  busy: boolean;
  error: string | null;
  onCancel: () => void;
  onSubmit: (value: TimeBlockDraftValue) => void;
  onDelete?: () => void;
}

export const TimeBlockModal: React.FC<TimeBlockModalProps> = ({
  mode,
  day,
  initial,
  busy,
  error,
  onCancel,
  onSubmit,
  onDelete,
}) => {
  const [content, setContent] = useState(initial.content);
  const [startClock, setStartClock] = useState(initial.startClock);
  const [endClock, setEndClock] = useState(initial.endClock);
  const [color, setColor] = useState(initial.color);
  const [localError, setLocalError] = useState<string | null>(null);
  const [confirmDelete, setConfirmDelete] = useState(false);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !busy) onCancel();
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [busy, onCancel]);

  const startMins = clockToMinutes(startClock);
  const endMins = clockToMinutes(endClock);
  const durationSec =
    startMins !== null && endMins !== null && endMins > startMins ? (endMins - startMins) * 60 : null;

  const activeSwatch = resolveTimeBlockSwatch(color);
  const displayError = localError ?? error;

  const handleQuickDuration = (minutes: number) => {
    const base = startMins ?? 540;
    const nextEnd = Math.min(1440, base + minutes);
    setEndClock(nextEnd === 1440 ? '23:59' : minutesToClock(nextEnd));
    setLocalError(null);
  };

  const handleSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    const trimmed = content.trim();
    if (!trimmed) {
      setLocalError('请输入时段记录内容');
      return;
    }
    if (trimmed.length > 200) {
      setLocalError('内容不能超过 200 个字符');
      return;
    }
    if (startMins === null || endMins === null || endMins <= startMins) {
      setLocalError('结束时间必须晚于开始时间');
      return;
    }
    setLocalError(null);
    onSubmit({
      content: trimmed,
      startClock,
      endClock,
      color: color.toLowerCase(),
    });
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-slate-900/35 backdrop-blur-[2px] p-4"
      onClick={(e) => {
        if (e.target === e.currentTarget && !busy) onCancel();
      }}
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-label={mode === 'create' ? '新建时段记录' : '编辑时段记录'}
        className="w-full max-w-md rounded-2xl bg-white shadow-2xl border border-slate-100 overflow-hidden animate-fade-in"
      >
        <div className="flex items-center justify-between px-6 py-4 bg-gradient-to-r from-indigo-50/70 to-white border-b border-slate-100">
          <div className="flex items-center gap-2 text-slate-800 font-bold text-base">
            <FileText size={18} className="text-indigo-500" />
            <span>{mode === 'create' ? '新建时段记录' : '编辑时段记录'}</span>
          </div>
          <button
            type="button"
            disabled={busy}
            onClick={onCancel}
            aria-label="关闭"
            className="p-1.5 rounded-lg text-slate-400 hover:text-slate-600 hover:bg-slate-100 transition-colors"
          >
            <X size={18} />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="p-6 space-y-5">
          <div>
            <div className="flex items-center justify-between mb-1.5">
              <label
                htmlFor="time-block-content"
                className="flex items-center gap-1.5 text-xs font-bold text-slate-700"
              >
                <FileText size={13} className="text-slate-400" />
                内容
              </label>
              <span className="text-[11px] text-slate-400">{content.trim().length}/200</span>
            </div>
            <textarea
              id="time-block-content"
              rows={2}
              maxLength={200}
              autoFocus
              value={content}
              onChange={(e) => {
                setContent(e.target.value);
                setLocalError(null);
              }}
              placeholder="输入这段时间在做什么…"
              className="w-full rounded-xl border border-indigo-200 px-3.5 py-2.5 text-sm text-slate-800 placeholder:text-slate-400 focus:outline-none focus:ring-2 focus:ring-indigo-200 focus:border-indigo-400 resize-none"
            />
          </div>

          <div>
            <div className="flex items-center justify-between mb-1.5">
              <span className="flex items-center gap-1.5 text-xs font-bold text-slate-700">
                <Clock size={13} className="text-slate-400" />
                时间（{day}）
              </span>
              <span className="text-xs font-semibold text-indigo-600">
                {durationSec !== null ? formatDuration(durationSec) : '时间无效'}
              </span>
            </div>
            <div className="flex items-center gap-2.5">
              <input
                type="time"
                aria-label="开始时间"
                value={startClock}
                onChange={(e) => {
                  setStartClock(e.target.value);
                  setLocalError(null);
                }}
                className="flex-1 rounded-xl border border-slate-200 bg-slate-50/70 px-3 py-2 text-sm font-mono font-semibold text-slate-800 focus:outline-none focus:ring-2 focus:ring-indigo-200 focus:bg-white"
              />
              <span className="text-slate-400 font-medium">→</span>
              <input
                type="time"
                aria-label="结束时间"
                value={endClock}
                onChange={(e) => {
                  setEndClock(e.target.value);
                  setLocalError(null);
                }}
                className="flex-1 rounded-xl border border-slate-200 bg-slate-50/70 px-3 py-2 text-sm font-mono font-semibold text-slate-800 focus:outline-none focus:ring-2 focus:ring-indigo-200 focus:bg-white"
              />
            </div>
            <div className="flex items-center gap-1.5 mt-2">
              {[
                [30, '+30分'],
                [60, '+1小时'],
                [120, '+2小时'],
              ].map(([mins, label]) => (
                <button
                  key={mins}
                  type="button"
                  onClick={() => handleQuickDuration(mins as number)}
                  className="px-2.5 py-1 rounded-full text-[11px] font-medium text-slate-500 bg-slate-100 hover:bg-indigo-50 hover:text-indigo-600 transition-colors"
                >
                  {label}
                </button>
              ))}
            </div>
          </div>

          <div>
            <div className="flex items-center justify-between mb-2">
              <span className="flex items-center gap-1.5 text-xs font-bold text-slate-700">
                <Palette size={13} className="text-slate-400" />
                颜色
              </span>
              <span className="text-xs text-slate-400">{activeSwatch.name}</span>
            </div>
            <div className="grid grid-cols-5 gap-2.5">
              {TIME_BLOCK_PALETTE.map((swatch) => {
                const selected = swatch.fill === color.toLowerCase();
                return (
                  <button
                    key={swatch.id}
                    type="button"
                    aria-label={`颜色 ${swatch.name}`}
                    aria-pressed={selected}
                    onClick={() => setColor(swatch.fill)}
                    className={`h-8 rounded-lg transition-all ${
                      selected
                        ? 'ring-2 ring-slate-800 ring-offset-2 scale-[1.03]'
                        : 'hover:scale-105 border border-black/5'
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
              className="rounded-xl bg-red-50 border border-red-100 px-3 py-2 text-xs text-red-600 font-medium"
            >
              {displayError}
            </p>
          )}

          <div className="flex items-center justify-between pt-2 border-t border-slate-100">
            <div>
              {mode === 'edit' && onDelete && (
                confirmDelete ? (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={onDelete}
                    className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-xl bg-red-600 text-white text-sm font-medium hover:bg-red-700 disabled:opacity-50"
                  >
                    <Trash2 size={15} />
                    确认删除
                  </button>
                ) : (
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => setConfirmDelete(true)}
                    className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-xl border border-red-200 text-red-600 hover:bg-red-50 text-sm font-medium disabled:opacity-50"
                  >
                    <Trash2 size={15} />
                    删除
                  </button>
                )
              )}
            </div>

            <div className="flex items-center gap-2">
              <button
                type="button"
                disabled={busy}
                onClick={onCancel}
                className="px-4 py-2 rounded-xl text-sm font-medium text-slate-600 hover:bg-slate-100 transition-colors"
              >
                取消
              </button>
              <button
                type="submit"
                disabled={busy}
                className="inline-flex items-center gap-1.5 px-5 py-2 rounded-xl bg-indigo-500 text-white text-sm font-semibold hover:bg-indigo-600 shadow-sm disabled:opacity-50 transition-colors"
              >
                <Save size={15} />
                保存
              </button>
            </div>
          </div>
        </form>
      </div>
    </div>
  );
};
