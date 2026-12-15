import React, { useState } from 'react';
import {
  ArrowDown,
  ArrowUp,
  Check,
  Edit3,
  Plus,
  Sparkles,
  Trash2,
  X,
} from 'lucide-react';
import type { MoodFactorDto, MoodWordDto } from '@bridge/types';
import {
  isHexDark,
  MOOD_COLOR_OPTIONS,
  MOOD_ICON_MAP,
  MOOD_ICON_OPTIONS,
} from './moodColor';

interface WordDraft {
  id?: string;
  name: string;
  icon: string;
  color: string;
  suggestedScore: number;
}

export interface LexiconManagerModalProps {
  words: readonly MoodWordDto[];
  factors: readonly MoodFactorDto[];
  busy: boolean;
  errorMessage: string | null;
  onClose: () => void;
  onCreateWord: (input: {
    name: string;
    icon: string;
    color: string;
    suggestedScore: number;
  }) => Promise<void>;
  onUpdateWord: (input: {
    wordId: string;
    name: string;
    icon: string;
    color: string;
    suggestedScore: number;
  }) => Promise<void>;
  onDeleteWord: (wordId: string) => Promise<void>;
  onReorderWords: (orderedIds: string[]) => Promise<void>;
  onCreateFactor: (name: string) => Promise<void>;
  onUpdateFactor: (factorId: string, name: string) => Promise<void>;
  onDeleteFactor: (factorId: string) => Promise<void>;
  onReorderFactors: (orderedIds: string[]) => Promise<void>;
}

export const LexiconManagerModal: React.FC<LexiconManagerModalProps> = ({
  words,
  factors,
  busy,
  errorMessage,
  onClose,
  onCreateWord,
  onUpdateWord,
  onDeleteWord,
  onReorderWords,
  onCreateFactor,
  onUpdateFactor,
  onDeleteFactor,
  onReorderFactors,
}) => {
  const [activeTab, setActiveTab] = useState<'words' | 'factors'>('words');
  const [editingWord, setEditingWord] = useState<WordDraft | null>(null);
  const [editingFactorId, setEditingFactorId] = useState<string | null>(null);
  const [editingFactorName, setEditingFactorName] = useState('');
  const [newFactorName, setNewFactorName] = useState('');
  const [localError, setLocalError] = useState<string | null>(null);

  const displayError = localError ?? errorMessage;

  const handleSaveWord = async () => {
    if (!editingWord) return;
    const trimmed = editingWord.name.trim();
    if (!trimmed) {
      setLocalError('请输入心情词名称');
      return;
    }
    setLocalError(null);
    try {
      if (editingWord.id) {
        await onUpdateWord({
          wordId: editingWord.id,
          name: trimmed,
          icon: editingWord.icon,
          color: editingWord.color,
          suggestedScore: editingWord.suggestedScore,
        });
      } else {
        await onCreateWord({
          name: trimmed,
          icon: editingWord.icon,
          color: editingWord.color,
          suggestedScore: editingWord.suggestedScore,
        });
      }
      setEditingWord(null);
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '保存心情词失败');
    }
  };

  const handleMoveWord = async (index: number, delta: -1 | 1) => {
    const target = index + delta;
    if (target < 0 || target >= words.length) return;
    const ids = words.map((w) => w.id);
    const current = ids[index]!;
    ids[index] = ids[target]!;
    ids[target] = current;
    setLocalError(null);
    try {
      await onReorderWords(ids);
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '调整顺序失败');
    }
  };

  const handleMoveFactor = async (index: number, delta: -1 | 1) => {
    const target = index + delta;
    if (target < 0 || target >= factors.length) return;
    const ids = factors.map((f) => f.id);
    const current = ids[index]!;
    ids[index] = ids[target]!;
    ids[target] = current;
    setLocalError(null);
    try {
      await onReorderFactors(ids);
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '调整顺序失败');
    }
  };

  const handleCreateFactorSubmit = async () => {
    const trimmed = newFactorName.trim();
    if (!trimmed) return;
    setLocalError(null);
    try {
      await onCreateFactor(trimmed);
      setNewFactorName('');
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '新增影响因素失败');
    }
  };

  const handleSaveFactorEdit = async (factorId: string) => {
    const trimmed = editingFactorName.trim();
    if (!trimmed) {
      setLocalError('请输入影响因素名称');
      return;
    }
    setLocalError(null);
    try {
      await onUpdateFactor(factorId, trimmed);
      setEditingFactorId(null);
      setEditingFactorName('');
    } catch (err) {
      setLocalError(err instanceof Error ? err.message : '修改影响因素失败');
    }
  };

  return (
    <div
      data-testid="mood-lexicon-modal"
      className="fixed inset-0 z-[60] flex items-center justify-center p-6 bg-black/20 backdrop-blur-md"
      role="dialog"
      aria-modal="true"
      aria-label="管理个人词库"
    >
      <div className="w-full max-w-lg bg-white/92 text-slate-800 border border-white/80 backdrop-blur-xl rounded-[40px] p-8 sm:p-10 shadow-2xl">
        <div className="flex justify-between items-center mb-6">
          <div>
            <h3 className="text-xl font-light tracking-wider text-slate-800">
              {editingWord
                ? editingWord.id
                  ? '编辑心情词'
                  : '新增心情词'
                : '个人词库管理'}
            </h3>
            <p className="text-[11px] text-slate-400 mt-1">
              修改或删除词条不会影响已保存的历史记录
            </p>
          </div>
          <button
            type="button"
            aria-label="关闭词库管理"
            onClick={onClose}
            className="p-2 rounded-full text-slate-400 hover:text-slate-700 hover:bg-black/5 transition-colors cursor-pointer"
          >
            <X size={20} />
          </button>
        </div>

        {!editingWord && (
          <div className="flex bg-slate-100/90 p-1 rounded-2xl mb-6">
            <button
              type="button"
              data-testid="lexicon-tab-words"
              onClick={() => {
                setActiveTab('words');
                setLocalError(null);
              }}
              className={`flex-1 py-2 text-xs font-semibold rounded-xl transition-all cursor-pointer ${
                activeTab === 'words'
                  ? 'bg-white text-slate-900 shadow-sm'
                  : 'text-slate-500 hover:text-slate-700'
              }`}
            >
              心情词库 ({words.length})
            </button>
            <button
              type="button"
              data-testid="lexicon-tab-factors"
              onClick={() => {
                setActiveTab('factors');
                setLocalError(null);
              }}
              className={`flex-1 py-2 text-xs font-semibold rounded-xl transition-all cursor-pointer ${
                activeTab === 'factors'
                  ? 'bg-white text-slate-900 shadow-sm'
                  : 'text-slate-500 hover:text-slate-700'
              }`}
            >
              影响因素词库 ({factors.length})
            </button>
          </div>
        )}

        {displayError && (
          <div className="mb-4 px-3.5 py-2 rounded-2xl bg-rose-50 text-rose-600 text-xs">
            {displayError}
          </div>
        )}

        {/* Word Editor Form */}
        {editingWord ? (
          <div className="space-y-5">
            <div className="grid grid-cols-2 gap-4">
              <div className="space-y-2">
                <label className="text-[11px] text-slate-500 font-medium">词条名称</label>
                <div className="h-12 flex items-center bg-slate-100/70 rounded-2xl px-4">
                  <input
                    type="text"
                    maxLength={16}
                    autoFocus
                    placeholder="如：平静、充实"
                    value={editingWord.name}
                    onChange={(e) => setEditingWord({ ...editingWord, name: e.target.value })}
                    className="w-full bg-transparent border-none text-base font-light text-slate-800 focus:outline-none placeholder:text-slate-400"
                  />
                </div>
              </div>

              <div className="space-y-2">
                <div className="flex justify-between items-center">
                  <label className="text-[11px] text-slate-500 font-medium">参考分数</label>
                  <span className="text-xs font-bold text-slate-700 tabular-nums">
                    {editingWord.suggestedScore}
                  </span>
                </div>
                <div className="h-12 flex items-center bg-slate-100/70 rounded-2xl px-4">
                  <input
                    type="range"
                    min={0}
                    max={100}
                    step={5}
                    value={editingWord.suggestedScore}
                    onChange={(e) =>
                      setEditingWord({
                        ...editingWord,
                        suggestedScore: parseInt(e.target.value, 10),
                      })
                    }
                    className="w-full cursor-pointer accent-slate-800"
                  />
                </div>
              </div>
            </div>

            <div className="space-y-2">
              <label className="text-[11px] text-slate-500 font-medium">选择图标</label>
              <div className="flex flex-wrap gap-2 max-h-[112px] overflow-y-auto lp-mood-scrollbar pr-1">
                {MOOD_ICON_OPTIONS.map((iconName) => {
                  const Icon = MOOD_ICON_MAP[iconName] ?? Sparkles;
                  const active = editingWord.icon === iconName;
                  return (
                    <button
                      key={iconName}
                      type="button"
                      onClick={() => setEditingWord({ ...editingWord, icon: iconName })}
                      className={`p-2.5 rounded-2xl transition-all cursor-pointer ${
                        active
                          ? 'bg-slate-900 text-white shadow-md'
                          : 'bg-slate-100 text-slate-500 hover:bg-slate-200/80'
                      }`}
                    >
                      <Icon size={17} />
                    </button>
                  );
                })}
              </div>
            </div>

            <div className="space-y-2">
              <label className="text-[11px] text-slate-500 font-medium">标签配色</label>
              <div className="flex flex-wrap gap-2">
                {MOOD_COLOR_OPTIONS.map((color) => {
                  const active = editingWord.color.toLowerCase() === color.toLowerCase();
                  return (
                    <button
                      key={color}
                      type="button"
                      onClick={() => setEditingWord({ ...editingWord, color })}
                      className={`w-9 h-9 rounded-full transition-all border-2 flex items-center justify-center cursor-pointer ${
                        active ? 'border-slate-900 scale-110' : 'border-transparent opacity-75 hover:opacity-100'
                      }`}
                      style={{ backgroundColor: color }}
                    >
                      {active && (
                        <Check
                          size={14}
                          className={isHexDark(color) ? 'text-white' : 'text-slate-800'}
                        />
                      )}
                    </button>
                  );
                })}
              </div>
            </div>

            <div className="flex gap-3 pt-2">
              <button
                type="button"
                onClick={() => {
                  setEditingWord(null);
                  setLocalError(null);
                }}
                className="flex-1 py-3.5 rounded-3xl text-xs font-medium text-slate-500 hover:bg-slate-100 transition-all cursor-pointer"
              >
                取消
              </button>
              <button
                type="button"
                disabled={busy}
                onClick={() => void handleSaveWord()}
                className="flex-1 py-3.5 rounded-3xl bg-slate-900 text-white text-xs font-bold tracking-widest shadow-lg hover:bg-slate-800 transition-all cursor-pointer disabled:opacity-40"
              >
                保存心情词
              </button>
            </div>
          </div>
        ) : activeTab === 'words' ? (
          <>
            <div className="space-y-2 mb-6 max-h-[42vh] overflow-y-auto lp-mood-scrollbar pr-1">
              {words.map((word, index) => {
                const Icon = MOOD_ICON_MAP[word.icon] ?? Sparkles;
                return (
                  <div
                    key={word.id}
                    className="flex items-center justify-between p-3 rounded-3xl bg-slate-50 hover:bg-slate-100/80 transition-colors"
                  >
                    <button
                      type="button"
                      onClick={() =>
                        setEditingWord({
                          id: word.id,
                          name: word.name,
                          icon: word.icon,
                          color: word.color,
                          suggestedScore: word.suggested_score,
                        })
                      }
                      className="flex items-center gap-3 flex-1 text-left cursor-pointer"
                    >
                      <div
                        className="w-8 h-8 rounded-full flex items-center justify-center shadow-inner shrink-0"
                        style={{ backgroundColor: word.color }}
                      >
                        <Icon
                          size={14}
                          className={isHexDark(word.color) ? 'text-white' : 'text-slate-800'}
                        />
                      </div>
                      <div className="flex flex-col">
                        <span className="text-sm font-medium text-slate-800 leading-tight">
                          {word.name}
                        </span>
                        <span className="text-[10px] text-slate-400 tabular-nums">
                          参考分数 {word.suggested_score}
                        </span>
                      </div>
                    </button>

                    <div className="flex items-center gap-0.5">
                      <button
                        type="button"
                        disabled={busy || index === 0}
                        aria-label={`上移 ${word.name}`}
                        onClick={() => void handleMoveWord(index, -1)}
                        className="p-1.5 rounded-full text-slate-400 hover:text-slate-700 hover:bg-white disabled:opacity-25 cursor-pointer"
                      >
                        <ArrowUp size={13} />
                      </button>
                      <button
                        type="button"
                        disabled={busy || index === words.length - 1}
                        aria-label={`下移 ${word.name}`}
                        onClick={() => void handleMoveWord(index, 1)}
                        className="p-1.5 rounded-full text-slate-400 hover:text-slate-700 hover:bg-white disabled:opacity-25 cursor-pointer"
                      >
                        <ArrowDown size={13} />
                      </button>
                      <button
                        type="button"
                        disabled={busy}
                        aria-label={`删除 ${word.name}`}
                        onClick={() => void onDeleteWord(word.id)}
                        className="p-1.5 rounded-full text-slate-400 hover:text-rose-500 hover:bg-rose-50 disabled:opacity-25 cursor-pointer"
                      >
                        <Trash2 size={13} />
                      </button>
                    </div>
                  </div>
                );
              })}
            </div>

            <button
              type="button"
              onClick={() =>
                setEditingWord({
                  name: '',
                  icon: 'Sparkles',
                  color: '#fed7aa',
                  suggestedScore: 60,
                })
              }
              className="w-full py-3.5 rounded-3xl border border-dashed border-slate-300 text-xs font-medium text-slate-600 hover:text-slate-900 hover:bg-slate-50 transition-all flex items-center justify-center gap-2 cursor-pointer"
            >
              <Plus size={14} /> 新增心情词
            </button>
          </>
        ) : (
          <>
            <div className="space-y-2 mb-5 max-h-[38vh] overflow-y-auto lp-mood-scrollbar pr-1">
              {factors.map((factor, index) => {
                const isEditing = editingFactorId === factor.id;
                return (
                  <div
                    key={factor.id}
                    className="flex items-center justify-between gap-2 px-4 py-2.5 rounded-2xl bg-slate-50 hover:bg-slate-100/80 transition-colors"
                  >
                    {isEditing ? (
                      <div className="flex items-center gap-2 flex-1">
                        <input
                          type="text"
                          autoFocus
                          maxLength={16}
                          value={editingFactorName}
                          onChange={(e) => setEditingFactorName(e.target.value)}
                          onKeyDown={(e) => {
                            if (e.key === 'Enter') void handleSaveFactorEdit(factor.id);
                            if (e.key === 'Escape') {
                              setEditingFactorId(null);
                              setEditingFactorName('');
                            }
                          }}
                          className="flex-1 bg-white border border-slate-200 rounded-xl px-3 py-1 text-sm text-slate-800 focus:outline-none focus:border-slate-500"
                        />
                        <button
                          type="button"
                          disabled={busy}
                          aria-label="确认修改因素"
                          onClick={() => void handleSaveFactorEdit(factor.id)}
                          className="p-1.5 rounded-full bg-slate-900 text-white hover:bg-slate-700 cursor-pointer"
                        >
                          <Check size={13} />
                        </button>
                        <button
                          type="button"
                          aria-label="取消修改因素"
                          onClick={() => {
                            setEditingFactorId(null);
                            setEditingFactorName('');
                          }}
                          className="p-1.5 rounded-full text-slate-400 hover:text-slate-700 cursor-pointer"
                        >
                          <X size={13} />
                        </button>
                      </div>
                    ) : (
                      <>
                        <span className="text-sm font-medium text-slate-700 truncate">
                          {factor.name}
                        </span>
                        <div className="flex items-center gap-0.5 shrink-0">
                          <button
                            type="button"
                            disabled={busy}
                            aria-label={`编辑 ${factor.name}`}
                            onClick={() => {
                              setEditingFactorId(factor.id);
                              setEditingFactorName(factor.name);
                            }}
                            className="p-1.5 rounded-full text-slate-400 hover:text-indigo-600 hover:bg-white cursor-pointer"
                          >
                            <Edit3 size={13} />
                          </button>
                          <button
                            type="button"
                            disabled={busy || index === 0}
                            aria-label={`上移 ${factor.name}`}
                            onClick={() => void handleMoveFactor(index, -1)}
                            className="p-1.5 rounded-full text-slate-400 hover:text-slate-700 hover:bg-white disabled:opacity-25 cursor-pointer"
                          >
                            <ArrowUp size={13} />
                          </button>
                          <button
                            type="button"
                            disabled={busy || index === factors.length - 1}
                            aria-label={`下移 ${factor.name}`}
                            onClick={() => void handleMoveFactor(index, 1)}
                            className="p-1.5 rounded-full text-slate-400 hover:text-slate-700 hover:bg-white disabled:opacity-25 cursor-pointer"
                          >
                            <ArrowDown size={13} />
                          </button>
                          <button
                            type="button"
                            disabled={busy}
                            aria-label={`删除 ${factor.name}`}
                            onClick={() => void onDeleteFactor(factor.id)}
                            className="p-1.5 rounded-full text-slate-400 hover:text-rose-500 hover:bg-rose-50 disabled:opacity-25 cursor-pointer"
                          >
                            <Trash2 size={13} />
                          </button>
                        </div>
                      </>
                    )}
                  </div>
                );
              })}
            </div>

            <div className="flex items-center gap-2">
              <input
                type="text"
                maxLength={16}
                value={newFactorName}
                onChange={(e) => setNewFactorName(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') void handleCreateFactorSubmit();
                }}
                placeholder="输入新影响因素，如：睡眠、散步"
                className="flex-1 bg-slate-100/80 border border-slate-200/70 rounded-full px-4 py-2.5 text-xs text-slate-800 focus:outline-none focus:border-slate-500 placeholder:text-slate-400"
              />
              <button
                type="button"
                disabled={busy || !newFactorName.trim()}
                onClick={() => void handleCreateFactorSubmit()}
                className="px-5 py-2.5 rounded-full bg-slate-900 text-white text-xs font-bold hover:bg-slate-800 transition-colors cursor-pointer disabled:opacity-35"
              >
                添加
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
};
