import React, { useMemo, useState } from 'react';
import { Book, Edit3, Filter, Search, Trash2, X } from 'lucide-react';
import type { MediaAttachmentDto, MoodEntryDto } from '@bridge/types';
import { MediaStrip } from '@renderer/features/media';
import { DateSelect } from './DateSelect';
import { EmotionChart, type ActiveChartTagFilter } from './EmotionChart';
import { getMoodEntryLabel, getMoodStyleByScore } from './moodColor';
import { isoToLocalDateKey } from './moodStats';

const EMPTY_MEDIA: MediaAttachmentDto[] = [];

export interface EmotionRecordProps {
  initialId?: string;
  initialDay?: string;
  entries: readonly MoodEntryDto[];
  mediaByEntryId: ReadonlyMap<string, MediaAttachmentDto[]>;
  deletingId: string | null;
  onCreate: () => void;
  onEdit: (entry: MoodEntryDto) => void;
  onDelete: (entryId: string) => void;
}

export const EmotionRecord: React.FC<EmotionRecordProps> = ({
  entries,
  initialId,
  initialDay,
  mediaByEntryId,
  deletingId,
  onCreate,
  onEdit,
  onDelete,
}) => {
  const [filterDate, setFilterDate] = useState<string>(initialDay ?? '');
  const [selectedEntryId, setSelectedEntryId] = useState<string | null>(initialId || null);
  const [activeTag, setActiveTag] = useState<ActiveChartTagFilter | null>(null);
  const [searchOpen, setSearchOpen] = useState(false);
  const [showChart, setShowChart] = useState(false);
  const [keyword, setKeyword] = useState('');
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);

  const selectedEntry = useMemo(
    () => (selectedEntryId ? entries.find((e) => e.id === selectedEntryId) ?? null : null),
    [entries, selectedEntryId],
  );

  const filteredEntries = useMemo(() => {
    const trimmedKeyword = keyword.trim().toLowerCase();

    return entries.filter((entry) => {
      if (selectedEntryId && entry.id !== selectedEntryId) {
        return false;
      }
      if (!selectedEntryId && filterDate && isoToLocalDateKey(entry.occurred_at) !== filterDate) {
        return false;
      }
      if (activeTag) {
        const match =
          activeTag.kind === 'words'
            ? entry.mood_words.includes(activeTag.name)
            : entry.factors.includes(activeTag.name);
        if (!match) return false;
      }
      if (trimmedKeyword) {
        const hit =
          entry.content.toLowerCase().includes(trimmedKeyword) ||
          getMoodEntryLabel(entry.score, entry.mood_words).toLowerCase().includes(trimmedKeyword) ||
          entry.factors.some((f) => f.toLowerCase().includes(trimmedKeyword));
        if (!hit) return false;
      }
      return true;
    });
  }, [entries, selectedEntryId, filterDate, activeTag, keyword]);

  const hasActiveFilter = Boolean(selectedEntryId || filterDate || activeTag || keyword.trim());

  const clearAllFilters = () => {
    setSelectedEntryId(null);
    setFilterDate('');
    setActiveTag(null);
    setKeyword('');
  };

  return (
    <div className="w-full h-full pt-20 px-4 md:px-8 lg:px-10 flex flex-col lg:flex-row gap-3 lg:gap-5 pb-4 overflow-hidden">
      <div className="flex justify-center gap-1 lg:hidden" role="group" aria-label="心情记录视图">
        {['记录', '趋势'].map((label, i) => (
          <button
            key={label}
            type="button"
            aria-pressed={showChart === (i === 1)}
            className="rounded-lg px-5 py-1.5 text-sm text-slate-600 aria-pressed:bg-white aria-pressed:font-medium aria-pressed:text-indigo-700 aria-pressed:shadow-sm"
            onClick={() => setShowChart(i === 1)}
          >
            {label}
          </button>
        ))}
      </div>
      <div className={`w-full lg:w-[45%] flex-1 lg:flex-none min-h-0 ${showChart ? 'flex' : 'hidden'} lg:flex flex-col rounded-3xl overflow-hidden shadow-sm bg-white/40 border border-white/50`}>
        <EmotionChart
          entries={entries}
          className="h-full w-full border-none shadow-none rounded-none bg-transparent"
          selectedDate={filterDate}
          selectedEntryId={selectedEntryId}
          activeTag={activeTag}
          onSelectEntry={(entryId, dateIso) => {
            setShowChart(false);
            setSelectedEntryId(entryId);
            setFilterDate(dateIso);
          }}
          onSelectTag={(tag) => {
            setShowChart(false);
            setActiveTag(tag);
            setSelectedEntryId(null);
          }}
        />
      </div>

      {/* Right Section: Timeline Log with Media Collage (55%) */}
      <div className={`w-full min-w-0 flex-1 min-h-0 ${showChart ? 'hidden' : 'flex'} lg:flex flex-col bg-white/60 backdrop-blur-2xl rounded-3xl border border-white/60 shadow-sm overflow-hidden`}>
        <div className="px-5 py-3 border-b border-slate-100 bg-white/60 z-10 flex flex-wrap justify-between items-center gap-3">
          <h2 className="text-lg font-semibold text-slate-800">心情时间线</h2>

          <div className="flex items-center gap-2.5">
            {searchOpen ? (
              <div className="flex items-center gap-1.5 bg-white/90 border border-slate-200/80 rounded-full px-3 py-1 shadow-sm">
                <Search size={13} className="text-slate-400 shrink-0" />
                <input
                  type="text"
                  autoFocus
                  value={keyword}
                  onChange={(e) => setKeyword(e.target.value)}
                  placeholder="搜索备注、心情词或因素…"
                  aria-label="搜索心情记录"
                  onKeyDown={(e) => {
                    if (e.key === 'Escape' && !e.nativeEvent.isComposing) {
                      e.preventDefault();
                      e.stopPropagation();
                      setKeyword('');
                      setSearchOpen(false);
                    }
                  }}
                  className="bg-transparent border-none text-xs text-slate-700 w-36 sm:w-44 focus:outline-none placeholder:text-slate-400"
                />
                <button
                  type="button"
                  aria-label="关闭搜索"
                  onClick={() => {
                    setKeyword('');
                    setSearchOpen(false);
                  }}
                  className="text-slate-400 hover:text-slate-600 cursor-pointer"
                >
                  <X size={13} />
                </button>
              </div>
            ) : (
              <button
                type="button"
                aria-label="搜索心情记录"
                onClick={() => setSearchOpen(true)}
                className="p-2 rounded-full bg-white/90 border border-white/60 text-slate-500 hover:text-indigo-500 hover:bg-white shadow-sm transition-all cursor-pointer"
              >
                <Search size={14} />
              </button>
            )}

            <DateSelect
              value={filterDate}
              onChange={(d) => {
                setSelectedEntryId(null);
                setFilterDate(d);
              }}
              entries={entries}
            />

            <div className="hidden sm:flex text-xs font-medium text-indigo-700 bg-indigo-50 px-3 py-1.5 rounded-full tracking-wider shadow-sm tabular-nums">
              {filteredEntries.length} 条记录
            </div>
          </div>
        </div>

        {/* Active Filter Pill Bar (Scatter Dot / Tag / Date) */}
        {hasActiveFilter && filteredEntries.length > 0 && (
          <div className="px-7 py-2.5 bg-indigo-50/60 border-b border-indigo-100/60 flex items-center justify-between gap-2 text-xs text-indigo-700">
            <div className="flex flex-wrap items-center gap-2">
              {selectedEntry && (
                <span className="inline-flex items-center gap-1.5 font-medium">
                  已选中心情：
                  {new Date(selectedEntry.occurred_at).toLocaleString('zh-CN', {
                    month: 'numeric',
                    day: 'numeric',
                    hour: '2-digit',
                    minute: '2-digit',
                  })}{' '}
                  · {selectedEntry.score} 分
                </span>
              )}
              {!selectedEntry && filterDate && (
                <span className="font-medium">日期：{filterDate}</span>
              )}
              {activeTag && (
                <span className="px-2 py-0.5 rounded-full bg-white text-indigo-600 font-semibold border border-indigo-100">
                  {activeTag.kind === 'words' ? '心情词' : '影响因素'}：{activeTag.name}
                </span>
              )}
              {keyword.trim() && (
                <span className="px-2 py-0.5 rounded-full bg-white text-indigo-600 font-semibold border border-indigo-100">
                  关键词：{keyword.trim()}
                </span>
              )}
            </div>
            <button
              type="button"
              onClick={clearAllFilters}
              className="text-[11px] font-bold text-indigo-600 hover:text-indigo-800 underline underline-offset-2 shrink-0 cursor-pointer"
            >
              查看全部
            </button>
          </div>
        )}

        <div
          data-testid="mood-timeline-list"
          className="flex-1 overflow-y-auto p-4 md:p-5 space-y-3"
        >
          {filteredEntries.length === 0 ? (
            <div className="h-full flex flex-col items-center justify-center gap-4 min-h-[172px]">
              <div className="w-16 h-16 rounded-[1.5rem] bg-indigo-50 flex items-center justify-center transform -rotate-3 shadow-inner">
                {hasActiveFilter ? (
                  <Filter size={28} className="text-indigo-400" strokeWidth={1.5} />
                ) : (
                  <Book size={28} className="text-indigo-400" strokeWidth={1.5} />
                )}
              </div>
              <div className="text-center space-y-1.5">
                <span className="text-sm text-slate-700 block font-medium">
                  {hasActiveFilter ? '未找到符合条件的心情记录' : '还没有心情记录'}
                </span>
                <button
                  type="button"
                  onClick={hasActiveFilter ? clearAllFilters : onCreate}
                  className="mt-3 rounded-lg bg-indigo-50 px-4 py-2 text-sm font-medium text-indigo-700 hover:bg-indigo-100 cursor-pointer"
                >
                  {hasActiveFilter ? '清除筛选' : '记录心情'}
                </button>
              </div>
            </div>
          ) : (
            filteredEntries.map((entry) => {
              const dt = new Date(entry.occurred_at);
              const style = getMoodStyleByScore(entry.score);
              const entryMedia = mediaByEntryId.get(entry.id) ?? EMPTY_MEDIA;
              const isSelectedCard = selectedEntryId === entry.id;
              const isConfirmingDelete = confirmDeleteId === entry.id;

              return (
                <article
                  key={entry.id}
                  data-testid={`mood-entry-card-${entry.id}`}
                  className={`flex gap-4 sm:gap-5 items-start group p-5 rounded-[2rem] bg-white/85 hover:bg-white transition-all border shadow-sm hover:shadow-md relative ${
                    isSelectedCard
                      ? 'border-indigo-300 ring-2 ring-indigo-100'
                      : 'border-white ring-1 ring-slate-50'
                  }`}
                >
                  {/* Timestamp Column */}
                  <div className="w-12 shrink-0 pt-1 flex flex-col items-center gap-0.5">
                    <span className="text-sm font-bold text-slate-700 tabular-nums">
                      {String(dt.getDate()).padStart(2, '0')}
                    </span>
                    <span className="text-[10px] font-bold text-slate-400">
                      {dt.getMonth() + 1}月
                    </span>
                    <div className="h-full min-h-[20px] w-[1px] bg-indigo-100 my-2 group-last:hidden rounded-full" />
                  </div>

                  {/* Content Column */}
                  <div className="flex-1 min-w-0 relative">
                    {/* Header: Score Badge, Mood Words & Time */}
                    <div className="flex items-start justify-between gap-2 mb-3">
                      <div className="flex flex-wrap items-center gap-2">
                        <div
                          className="min-w-[2.25rem] h-8 px-2 rounded-xl flex items-center justify-center font-bold text-xs shadow-sm ring-2 ring-white tabular-score"
                          style={{
                            backgroundColor: style.color,
                            color: style.isDark ? '#ffffff' : '#1e293b',
                          }}
                          title={`心情：${entry.score} 分（${getMoodEntryLabel(entry.score, entry.mood_words)}）`}
                        >
                          {entry.score}
                        </div>
                        {entry.mood_words.length > 0 ? (
                          <div className="flex flex-wrap items-center gap-1.5">
                            {entry.mood_words.map((word) => (
                              <span
                                key={word}
                                className="text-xs font-bold text-slate-800 bg-slate-100/90 px-2.5 py-0.5 rounded-full"
                              >
                                {word}
                              </span>
                            ))}
                          </div>
                        ) : (
                          <span className="text-sm font-semibold text-slate-700">
                            {getMoodEntryLabel(entry.score, [])}
                          </span>
                        )}
                      </div>

                      <div className="flex items-center gap-2 shrink-0">
                        <span className="text-[10px] text-slate-400 font-medium bg-slate-50 px-2 py-1 rounded-full border border-slate-100 tabular-nums">
                          {dt.toLocaleTimeString('zh-CN', {
                            hour: '2-digit',
                            minute: '2-digit',
                            hour12: false,
                          })}
                        </span>

                        {isConfirmingDelete ? (
                          <div className="flex items-center gap-1 bg-rose-50 border border-rose-200 rounded-full px-2 py-0.5">
                            <button
                              type="button"
                              disabled={deletingId === entry.id}
                              onClick={() => {
                                setConfirmDeleteId(null);
                                if (selectedEntryId === entry.id) setSelectedEntryId(null);
                                onDelete(entry.id);
                              }}
                              className="text-[11px] font-bold text-rose-600 hover:text-rose-700 px-1 cursor-pointer disabled:opacity-40"
                            >
                              确认删除
                            </button>
                            <button
                              type="button"
                              onClick={() => setConfirmDeleteId(null)}
                              className="text-[11px] text-slate-500 hover:text-slate-700 px-1 cursor-pointer"
                            >
                              取消
                            </button>
                          </div>
                        ) : (
                          <div className="flex gap-1 opacity-0 group-hover:opacity-100 focus-within:opacity-100 transition-opacity duration-200">
                            <button
                              type="button"
                              onClick={() => onEdit(entry)}
                              className="p-1.5 text-slate-400 hover:text-indigo-600 hover:bg-indigo-50 rounded-full transition-colors cursor-pointer"
                              aria-label="编辑心情记录"
                              title="编辑"
                            >
                              <Edit3 size={14} />
                            </button>
                            <button
                              type="button"
                              onClick={() => setConfirmDeleteId(entry.id)}
                              className="p-1.5 text-slate-400 hover:text-rose-500 hover:bg-rose-50 rounded-full transition-colors cursor-pointer"
                              aria-label="删除心情记录"
                              title="删除"
                            >
                              <Trash2 size={14} />
                            </button>
                          </div>
                        )}
                      </div>
                    </div>

                    {/* Note Body */}
                    {entry.content && (
                      <p className="font-normal text-sm leading-relaxed text-slate-600 mb-3 whitespace-pre-wrap break-words">
                        {entry.content}
                      </p>
                    )}

                    {/* Attached Media Collage (Apple Journal Style, Preloaded -> Zero N+1) */}
                    {entryMedia.length > 0 && (
                      <MediaStrip
                        ownerType="mood_entry"
                        ownerId={entry.id}
                        editable={false}
                        preloadedItems={entryMedia}
                        variant="glass"
                        compact
                      />
                    )}

                    {/* Impact Factors */}
                    {entry.factors.length > 0 && (
                      <div className="flex flex-wrap gap-1.5 mt-2">
                        {entry.factors.map((factor) => (
                          <span
                            key={factor}
                            className="text-[10px] tracking-wide px-2.5 py-0.5 rounded-lg bg-indigo-50/80 text-indigo-600 font-semibold border border-indigo-100/50"
                          >
                            {factor}
                          </span>
                        ))}
                      </div>
                    )}
                  </div>
                </article>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
};
