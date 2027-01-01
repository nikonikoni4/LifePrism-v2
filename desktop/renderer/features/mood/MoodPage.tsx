import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ExpandableText } from '@renderer/shared/ui/ExpandableText';
import { Check, Clock, Plus, Settings2, Volume2, VolumeX, X } from 'lucide-react';
import type { MediaAttachmentDto, MoodEntryDto } from '@bridge/types';
import {
  MediaDropOverlay,
  MediaStrip,
  useCleanupOwnerMedia,
  useOwnerTypeMedia,
} from '@renderer/features/media';
import type { PageComponentProps } from '@renderer/shared/navigation';
import {
  useCreateMoodEntry,
  useCreateMoodFactor,
  useCreateMoodWord,
  useDeleteMoodEntry,
  useDeleteMoodFactor,
  useDeleteMoodWord,
  useMoodEntries,
  useMoodFactors,
  useMoodWords,
  useReorderMoodFactors,
  useReorderMoodWords,
  useUpdateMoodEntry,
  useUpdateMoodFactor,
  useUpdateMoodWord,
} from './api';
import { BlobBackground } from './BlobBackground';
import { EmotionRecord } from './EmotionRecord';
import { LexiconManagerModal } from './LexiconManagerModal';
import { getMoodStyleByScore } from './moodColor';
import { dateTimeLocalInputToIso, toDateTimeLocalInputValue } from './moodStats';
import { SensoryCanvas } from './SensoryCanvas';
import { ambientTone } from './sensoryAudio';
import {
  getAdaptiveInk,
  getSensoryMoodDescriptor,
  METAPHORS,
  rgbToCss,
  sampleAtmosphere,
} from './sensoryPalette';
import type { MetaphorId } from './sensoryTypes';

type MoodViewTab = 'present' | 'record';
type PresentStep = 'score' | 'tags' | 'write';

function generateDraftEntryId(): string {
  const raw =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID().replace(/-/g, '')
      : `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 10)}`;
  return `mood_${raw}`;
}

export const MoodPage: React.FC<PageComponentProps<'mindspace.mood'>> = ({ nav, params }) => {
  const entriesQuery = useMoodEntries();
  const wordsQuery = useMoodWords();
  const factorsQuery = useMoodFactors();
  const moodMediaQuery = useOwnerTypeMedia('mood_entry');

  const createEntryMutation = useCreateMoodEntry();
  const updateEntryMutation = useUpdateMoodEntry();
  const deleteEntryMutation = useDeleteMoodEntry();
  const createWordMutation = useCreateMoodWord();
  const updateWordMutation = useUpdateMoodWord();
  const reorderWordsMutation = useReorderMoodWords();
  const deleteWordMutation = useDeleteMoodWord();
  const createFactorMutation = useCreateMoodFactor();
  const updateFactorMutation = useUpdateMoodFactor();
  const reorderFactorsMutation = useReorderMoodFactors();
  const deleteFactorMutation = useDeleteMoodFactor();
  const cleanupOwnerMediaMutation = useCleanupOwnerMedia('mood_entry');

  const entries = useMemo(() => entriesQuery.data ?? [], [entriesQuery.data]);
  const words = useMemo(() => wordsQuery.data ?? [], [wordsQuery.data]);
  const factors = useMemo(() => factorsQuery.data ?? [], [factorsQuery.data]);

  const mediaByEntryId = useMemo(() => {
    const map = new Map<string, MediaAttachmentDto[]>();
    for (const item of moodMediaQuery.data ?? []) {
      const list = map.get(item.owner_id);
      if (list) {
        list.push(item);
      } else {
        map.set(item.owner_id, [item]);
      }
    }
    return map;
  }, [moodMediaQuery.data]);

  const [view, setView] = useState<MoodViewTab>(params.entryId || params.day ? 'record' : 'present');
  const [step, setStep] = useState<PresentStep>('score');
  const [metaphor, setMetaphor] = useState<MetaphorId>('curtain');
  const [score, setScore] = useState<number>(64);
  const [isDragging, setIsDragging] = useState<boolean>(false);
  const [hasInteracted, setHasInteracted] = useState<boolean>(false);
  const [soundEnabled, setSoundEnabled] = useState<boolean>(false);
  const [sealPulseCount, setSealPulseCount] = useState<number>(0);
  const [savedFeedback, setSavedFeedback] = useState<string | null>(null);

  const [selectedWords, setSelectedWords] = useState<string[]>([]);
  const [selectedFactors, setSelectedFactors] = useState<string[]>([]);
  const [note, setNote] = useState<string>('');
  const [occurredAtInput, setOccurredAtInput] = useState<string>(() => toDateTimeLocalInputValue());
  const [occurredAtTouched, setOccurredAtTouched] = useState<boolean>(false);
  const [editingOriginalOccurredAt, setEditingOriginalOccurredAt] = useState<{
    raw: string;
    input: string;
  } | null>(null);
  const [editingEntryId, setEditingEntryId] = useState<string | null>(null);
  const [draftEntryId, setDraftEntryId] = useState<string>(() => generateDraftEntryId());

  const [isManagingLexicon, setIsManagingLexicon] = useState(false);
  const [deletingId, setDeletingId] = useState<string | null>(null);
  const [saveError, setSaveError] = useState<string | null>(null);
  const writerCardRef = useRef<HTMLDivElement | null>(null);
  const [isDraggingMedia, setIsDraggingMedia] = useState(false);

  // Inline quick-add states in Step 2
  const [isAddingWord, setIsAddingWord] = useState(false);
  const [newWordName, setNewWordName] = useState('');
  const [isAddingFactor, setIsAddingFactor] = useState(false);
  const [newFactorName, setNewFactorName] = useState('');

  // Auto-clear quiet saved feedback whisper
  useEffect(() => {
    if (!savedFeedback) return;
    const timer = window.setTimeout(() => setSavedFeedback(null), 2800);
    return () => window.clearTimeout(timer);
  }, [savedFeedback]);

  // Track unsaved draftEntryId so abandoning a new entry cleans up uploaded temp media
  const unsavedDraftRef = useRef<{ id: string; committed: boolean }>({
    id: draftEntryId,
    committed: false,
  });
  const cleanupRef = useRef(cleanupOwnerMediaMutation.mutateAsync);
  cleanupRef.current = cleanupOwnerMediaMutation.mutateAsync;

  const cleanupAbandonedDraftIfNeeded = useCallback(
    (ownerIdToClean: string) => {
      const hasUploadedMedia = (mediaByEntryId.get(ownerIdToClean)?.length ?? 0) > 0;
      if (hasUploadedMedia) {
        void cleanupRef.current(ownerIdToClean);
      }
    },
    [mediaByEntryId],
  );

  useEffect(() => {
    return () => {
      const current = unsavedDraftRef.current;
      if (!current.committed && current.id) {
        void cleanupRef.current(current.id).catch(() => {});
      }
    };
  }, []);

  const score10 = score / 10;
  const atmosphere = useMemo(() => sampleAtmosphere(score10, metaphor), [score10, metaphor]);
  const ink = useMemo(() => getAdaptiveInk(atmosphere), [atmosphere]);
  const descriptor = useMemo(() => getSensoryMoodDescriptor(score10), [score10]);
  const isRecordView = view === 'record';
  const isOverlayOpen = !isRecordView && (step !== 'score' || isManagingLexicon);
  const activeMediaOwnerId = editingEntryId ?? draftEntryId;
  const scoreAccentStyle = useMemo(() => getMoodStyleByScore(score), [score]);

  const handleScoreChange = useCallback((nextScore: number) => {
    setScore(nextScore);
    setHasInteracted(true);
  }, []);

  const handleDragStateChange = useCallback((dragging: boolean) => {
    setIsDragging(dragging);
    if (dragging) setHasInteracted(true);
  }, []);

  const handleToggleSound = useCallback(() => {
    setSoundEnabled((prev) => {
      const next = !prev;
      if (next) {
        ambientTone.playGlidePulse(score / 10, true);
      }
      return next;
    });
  }, [score]);

  const resetPresentState = useCallback(
    (options?: { cleanDraftMedia?: boolean }) => {
      if (options?.cleanDraftMedia && !editingEntryId && !unsavedDraftRef.current.committed) {
        cleanupAbandonedDraftIfNeeded(draftEntryId);
      }
      const nextDraft = generateDraftEntryId();
      unsavedDraftRef.current = { id: nextDraft, committed: false };
      setDraftEntryId(nextDraft);
      setSelectedWords([]);
      setSelectedFactors([]);
      setNote('');
      setOccurredAtInput(toDateTimeLocalInputValue());
      setOccurredAtTouched(false);
      setEditingOriginalOccurredAt(null);
      setStep('score');
      setEditingEntryId(null);
      setSaveError(null);
      setIsAddingWord(false);
      setNewWordName('');
      setIsAddingFactor(false);
      setNewFactorName('');
    },
    [cleanupAbandonedDraftIfNeeded, draftEntryId, editingEntryId],
  );

  const toggleWord = (wordName: string) => {
    setSelectedWords((prev) =>
      prev.includes(wordName) ? prev.filter((w) => w !== wordName) : [...prev, wordName],
    );
  };

  const toggleFactor = (factorName: string) => {
    setSelectedFactors((prev) =>
      prev.includes(factorName) ? prev.filter((f) => f !== factorName) : [...prev, factorName],
    );
  };

  const handleQuickAddWord = async () => {
    const trimmed = newWordName.trim();
    if (!trimmed) {
      setIsAddingWord(false);
      return;
    }
    try {
      if (!words.some((w) => w.name === trimmed)) {
        await createWordMutation.mutateAsync({
          name: trimmed,
          suggestedScore: score,
          color: scoreAccentStyle.color.toLowerCase(),
        });
      }
      if (!selectedWords.includes(trimmed)) {
        setSelectedWords((prev) => [...prev, trimmed]);
      }
      setNewWordName('');
      setIsAddingWord(false);
    } catch (err) {
      setSaveError(err instanceof Error ? err.message : '添加心情词失败');
    }
  };

  const handleQuickAddFactor = async () => {
    const trimmed = newFactorName.trim();
    if (!trimmed) {
      setIsAddingFactor(false);
      return;
    }
    try {
      if (!factors.some((f) => f.name === trimmed)) {
        await createFactorMutation.mutateAsync({ name: trimmed });
      }
      if (!selectedFactors.includes(trimmed)) {
        setSelectedFactors((prev) => [...prev, trimmed]);
      }
      setNewFactorName('');
      setIsAddingFactor(false);
    } catch (err) {
      setSaveError(err instanceof Error ? err.message : '添加影响因素失败');
    }
  };

  const handleSaveEntry = async (mode: 'quick' | 'full') => {
    if (createEntryMutation.isPending || updateEntryMutation.isPending) return;
    setSaveError(null);

    let occurredIso: string | undefined;
    if (mode === 'full') {
      if (editingEntryId) {
        occurredIso =
          editingOriginalOccurredAt && occurredAtInput === editingOriginalOccurredAt.input
            ? editingOriginalOccurredAt.raw
            : (dateTimeLocalInputToIso(occurredAtInput) ?? undefined);
      } else if (occurredAtTouched) {
        occurredIso = dateTimeLocalInputToIso(occurredAtInput) ?? undefined;
      }
    }
    const wordsToSave = mode === 'quick' ? [] : selectedWords;
    const factorsToSave = mode === 'quick' ? [] : selectedFactors;
    const contentToSave = mode === 'quick' ? '' : note;
    const savingScore = score;
    const savingLabel = wordsToSave[0] ?? descriptor.label;

    try {
      if (editingEntryId) {
        await updateEntryMutation.mutateAsync({
          entryId: editingEntryId,
          score: savingScore,
          moodWords: wordsToSave,
          factors: factorsToSave,
          content: contentToSave,
          occurredAt: occurredIso,
        });
      } else {
        await createEntryMutation.mutateAsync({
          id: draftEntryId,
          score: savingScore,
          moodWords: wordsToSave,
          factors: factorsToSave,
          content: contentToSave,
          occurredAt: occurredIso,
        });
        unsavedDraftRef.current.committed = true;
      }

      const wasEditing = Boolean(editingEntryId);
      resetPresentState({ cleanDraftMedia: false });
      setSealPulseCount((c) => c + 1);
      setSavedFeedback(`${wasEditing ? '已更新' : '已保存'} · ${savingScore} ${savingLabel}`);
      ambientTone.playSealChime(savingScore / 10, soundEnabled);
    } catch (err) {
      setSaveError(err instanceof Error ? err.message : '保存心情记录失败，请稍后重试');
    }
  };

  const handleEditEntry = (entry: MoodEntryDto) => {
    if (!editingEntryId && !unsavedDraftRef.current.committed) {
      cleanupAbandonedDraftIfNeeded(draftEntryId);
    }
    setEditingEntryId(entry.id);
    setScore(entry.score);
    setSelectedWords([...entry.mood_words]);
    setSelectedFactors([...entry.factors]);
    setNote(entry.content);
    const inputValue = toDateTimeLocalInputValue(entry.occurred_at);
    setOccurredAtInput(inputValue);
    setOccurredAtTouched(false);
    setEditingOriginalOccurredAt({ raw: entry.occurred_at, input: inputValue });
    setHasInteracted(true);
    setSaveError(null);
    setView('present');
    setStep('write');
  };

  const handleDeleteEntry = async (entryId: string) => {
    setDeletingId(entryId);
    try {
      await deleteEntryMutation.mutateAsync(entryId);
    } finally {
      setDeletingId((prev) => (prev === entryId ? null : prev));
    }
  };

  const handleSwitchView = (nextView: MoodViewTab) => {
    if (nextView === 'record' && view === 'present' && !editingEntryId) {
      resetPresentState({ cleanDraftMedia: true });
    }
    if (nextView === 'present') {
      resetPresentState({ cleanDraftMedia: true });
    }
    setView(nextView);
  };

  const lexiconBusy =
    createWordMutation.isPending ||
    updateWordMutation.isPending ||
    deleteWordMutation.isPending ||
    reorderWordsMutation.isPending ||
    createFactorMutation.isPending ||
    updateFactorMutation.isPending ||
    deleteFactorMutation.isPending ||
    reorderFactorsMutation.isPending;

  return (
    <div
      data-testid="mood-page"
      className="relative h-full w-full overflow-hidden font-sans select-none"
      style={{
        backgroundColor: isRecordView ? '#ffffff' : rgbToCss(atmosphere.bgMid),
      }}
    >
      {/* Present View: Interactive Sensory Canvas (开帘 / 浅澜) */}
      {!isRecordView && (
        <SensoryCanvas
          score={score}
          metaphor={metaphor}
          soundEnabled={soundEnabled}
          sealPulseCount={sealPulseCount}
          interactive={step === 'score' && !isManagingLexicon}
          onScoreChange={handleScoreChange}
          onDragStateChange={handleDragStateChange}
        />
      )}

      {/* Record View: Original Pastel Floating Blobs */}
      {isRecordView && (
        <div className="absolute inset-0 z-0">
          <BlobBackground />
        </div>
      )}

      {/* Minimalist Gallery Top Navigation (Matches .scratch/心情首页滑块mvp TopNav) */}
      <header
        className={`absolute top-0 inset-x-0 z-30 pointer-events-none transition-opacity duration-300 ${
          !isRecordView && isDragging
            ? 'opacity-45'
            : isOverlayOpen
              ? 'opacity-0 pointer-events-none'
              : 'opacity-100'
        }`}
      >
        <div className="mx-auto flex max-w-6xl items-center justify-between gap-4 sm:gap-8 px-5 sm:px-10 h-14 sm:h-20">
          {/* Zone 1: Brand Wordmark / Present Return */}
          <div className="pointer-events-auto flex items-center gap-3 shrink-0">
            <button
              type="button"
              data-testid="mood-nav-present"
              aria-pressed={!isRecordView}
              onClick={() => handleSwitchView('present')}
              className="font-editorial text-lg sm:text-xl font-medium tracking-[0.22em] whitespace-nowrap transition-opacity duration-200 hover:opacity-75 cursor-pointer"
              style={{
                color: isRecordView ? '#1e293b' : ink.primary,
                opacity: isRecordView ? 0.55 : 1,
              }}
            >
              心境
            </button>
          </div>

          {/* Zone 2: Minimalist Metaphor Switcher (Unboxed Text Tabs on Present View) */}
          {!isRecordView ? (
            <nav
              aria-label="切换画布样式"
              className="pointer-events-auto flex items-center gap-5 sm:gap-8"
            >
              {METAPHORS.map((item) => {
                const active = item.id === metaphor;
                return (
                  <button
                    key={item.id}
                    type="button"
                    data-testid={`mood-metaphor-${item.id}`}
                    aria-pressed={active}
                    onClick={() => setMetaphor(item.id)}
                    className="relative min-h-[44px] px-1 text-sm tracking-[0.14em] whitespace-nowrap shrink-0 transition-colors duration-300 cursor-pointer focus-visible:outline-none focus-visible:underline focus-visible:underline-offset-8"
                    style={{
                      color: active ? ink.primary : ink.muted,
                      fontWeight: active ? 500 : 400,
                    }}
                  >
                    {item.label}
                    <span
                      aria-hidden="true"
                      className="absolute left-1/2 bottom-2.5 h-[1px] -translate-x-1/2 transition-all duration-300"
                      style={{
                        width: active ? '18px' : '0px',
                        backgroundColor: ink.primary,
                        opacity: active ? 0.78 : 0,
                      }}
                    />
                  </button>
                );
              })}
            </nav>
          ) : (
            <div />
          )}

          {/* Zone 3: Mood Record Switcher, Lexicon Settings & Back */}
          <div className="pointer-events-auto flex items-center gap-3 sm:gap-5 shrink-0">
            <button
              type="button"
              data-testid="mood-nav-record"
              onClick={() => handleSwitchView('record')}
              aria-label={`打开心情记录，共 ${entries.length} 条记录`}
              className="min-h-[44px] px-1.5 text-sm tracking-[0.12em] whitespace-nowrap shrink-0 transition-opacity duration-200 hover:opacity-75 cursor-pointer focus-visible:outline-none focus-visible:underline focus-visible:underline-offset-8"
              style={{
                color: isRecordView ? '#1e293b' : ink.primary,
                fontWeight: isRecordView ? 600 : 400,
              }}
            >
              <span>心情记录</span>
              {entries.length > 0 && (
                <span
                  className="ml-1.5 tabular-score text-xs transition-colors duration-300"
                  style={{ color: isRecordView ? '#64748b' : ink.muted }}
                >
                  · {entries.length}
                </span>
              )}
            </button>

            <button
              type="button"
              data-testid="mood-open-lexicon-btn"
              onClick={() => setIsManagingLexicon(true)}
              aria-label="管理心情词与影响因素词库"
              title="管理词库"
              className="p-2 rounded-full transition-opacity duration-200 hover:opacity-100 cursor-pointer"
              style={{ color: isRecordView ? '#64748b' : ink.muted }}
            >
              <Settings2 size={16} strokeWidth={1.6} />
            </button>

            <button
              type="button"
              onClick={() => {
                resetPresentState({ cleanDraftMedia: true });
                nav.goBack();
              }}
              aria-label={'返回' + (nav.backLabel ?? '心灵空间')}
              title={'返回' + (nav.backLabel ?? '心灵空间')}
              className="p-2 -mr-1 rounded-full transition-opacity duration-200 hover:opacity-100 cursor-pointer"
              style={{ color: isRecordView ? '#64748b' : ink.muted }}
            >
              <X size={18} strokeWidth={1.6} />
            </button>
          </div>
        </div>
      </header>

      {/* PRESENT VIEW — STEP 1: Serene Bottom Score Readout & Record Trigger */}
      {!isRecordView && step === 'score' && (
        <section
          data-testid="mood-step-score"
          aria-label="当前心情与记录"
          className="absolute bottom-0 inset-x-0 z-20 pointer-events-none"
        >
          <div className="mx-auto max-w-6xl px-5 sm:px-10 pb-7 sm:pb-11">
            <div className="flex flex-col items-center text-center">
              {saveError && (
                <div className="mb-3 px-4 py-1.5 rounded-full bg-rose-600/90 text-white text-xs shadow-md pointer-events-auto">
                  {saveError}
                </div>
              )}

              {/* Continuous 0-100 Score & Atmosphere Label */}
              <div className="flex items-baseline justify-center gap-4 sm:gap-5">
                <span
                  data-testid="mood-score-readout"
                  className="font-editorial tabular-score text-5xl sm:text-6xl font-normal tracking-tight leading-none transition-colors duration-300"
                  style={{ color: ink.primary }}
                >
                  {score}
                </span>
                <span
                  aria-hidden="true"
                  className="h-6 w-[1px] self-center transition-colors duration-300"
                  style={{ backgroundColor: ink.hairline }}
                />
                <span
                  data-testid="mood-label"
                  className="font-editorial text-2xl sm:text-3xl font-normal tracking-[0.2em] leading-none transition-colors duration-300"
                  style={{ color: ink.primary }}
                >
                  {descriptor.label}
                </span>
              </div>

              {/* Sensory Whisper or Gesture Cue */}
              <p
                role="status"
                className="mt-3 max-w-md text-xs sm:text-sm font-light tracking-[0.08em] leading-relaxed transition-colors duration-300"
                style={{ color: ink.secondary }}
              >
                {savedFeedback ?? (hasInteracted ? descriptor.whisper : '左右拖动或按方向键调整分数')}
              </p>

              {/* Recording Action Bar (Recedes quietly while dragging canvas) */}
              <div
                className={`mt-6 flex items-center justify-center gap-5 transition-opacity duration-300 ${
                  isDragging ? 'opacity-25 pointer-events-none' : 'opacity-100 pointer-events-auto'
                }`}
              >
                <button
                  type="button"
                  data-testid="mood-step1-next-btn"
                  onClick={() => setStep('tags')}
                  className="min-h-[44px] px-7 py-2.5 rounded-md text-sm tracking-[0.16em] whitespace-nowrap transition-transform duration-150 active:scale-[0.98] hover:opacity-90 cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-offset-2"
                  style={{
                    backgroundColor: ink.buttonBg,
                    color: ink.buttonText,
                  }}
                >
                  添加感受
                </button>
                <button
                  type="button"
                  data-testid="mood-quick-save-btn"
                  disabled={createEntryMutation.isPending}
                  onClick={() => void handleSaveEntry('quick')}
                  className="min-h-[44px] px-2 text-xs tracking-[0.14em] whitespace-nowrap transition-opacity duration-200 hover:opacity-100 opacity-70 cursor-pointer disabled:opacity-35"
                  style={{ color: ink.secondary }}
                >
                  直接保存
                </button>
              </div>
            </div>

            {/* Unobtrusive Bottom-Left Ambient Sound Toggle */}
            <div
              className={`absolute bottom-5 left-5 sm:bottom-8 sm:left-10 z-20 transition-opacity duration-300 ${
                isDragging ? 'opacity-25 pointer-events-none' : 'opacity-100 pointer-events-auto'
              }`}
            >
              <button
                type="button"
                onClick={handleToggleSound}
                aria-pressed={soundEnabled}
                aria-label={soundEnabled ? '关闭环境声息' : '开启环境声息'}
                className="flex min-h-[44px] min-w-[44px] items-center justify-center gap-1.5 text-xs tracking-[0.1em] transition-opacity duration-200 hover:opacity-80 cursor-pointer focus-visible:outline-none focus-visible:underline"
                style={{ color: ink.muted }}
              >
                {soundEnabled ? (
                  <Volume2 className="h-4 w-4 stroke-[1.5]" aria-hidden="true" />
                ) : (
                  <VolumeX className="h-4 w-4 stroke-[1.5]" aria-hidden="true" />
                )}
                <span className="hidden sm:inline whitespace-nowrap">
                  {soundEnabled ? '声息开' : '静默'}
                </span>
              </button>
            </div>
          </div>
        </section>
      )}

      {/* PRESENT VIEW — STEP 2 & STEP 3 OVERLAY (Harmonized Archival Mist Veil over live Canvas) */}
      {!isRecordView && (step === 'tags' || step === 'write') && (
        <main
          className="relative z-20 h-full w-full flex flex-col items-center justify-center p-6 bg-[#f7f5f0]/72 backdrop-blur-xl transition-all duration-300"
          style={{ color: ink.primary }}
        >
          {saveError && (
            <div className="mb-4 px-4 py-1.5 rounded-full bg-rose-600/90 text-white text-xs shadow-md">
              {saveError}
            </div>
          )}

          {/* STEP 2: Mood Words & Impact Factors (Multi-select Pill Clouds) */}
          {step === 'tags' && (
            <div
              data-testid="mood-step-tags"
              className="flex flex-col items-center w-full max-w-2xl max-h-[82vh] overflow-y-auto px-3 py-4"
            >
              <div className="flex items-baseline gap-3 mb-2">
                <span className="font-editorial tabular-score text-3xl font-normal">{score}</span>
                <span className="h-4 w-[1px]" style={{ backgroundColor: ink.hairline }} />
                <span className="font-editorial text-xl tracking-[0.18em]">{descriptor.label}</span>
              </div>
              <h2
                className="font-editorial text-2xl font-normal mb-2 tracking-wide text-center"
                style={{ color: ink.primary }}
              >
                选择此刻的感受与原因
              </h2>
              <p className="text-xs tracking-[0.16em] mb-8" style={{ color: ink.muted }}>
                均可多选或跳过
              </p>

              {/* Mood Words Section */}
              <div className="w-full mb-7">
                <div className="flex items-center justify-between mb-3 px-1">
                  <span
                    className="text-xs tracking-[0.18em] font-medium"
                    style={{ color: ink.secondary }}
                  >
                    心情词
                  </span>
                  <button
                    type="button"
                    onClick={() => setIsManagingLexicon(true)}
                    className="text-xs underline underline-offset-4 opacity-70 hover:opacity-100 cursor-pointer"
                    style={{ color: ink.muted }}
                  >
                    管理词库
                  </button>
                </div>

                <div className="flex flex-wrap justify-center gap-2.5">
                  {words.map((w) => {
                    const active = selectedWords.includes(w.name);
                    return (
                      <button
                        key={w.id}
                        type="button"
                        onClick={() => toggleWord(w.name)}
                        className={`px-4 py-2 rounded-full text-xs tracking-wider transition-all duration-200 border flex items-center gap-2 cursor-pointer ${
                          active ? 'shadow-md scale-[1.03] font-medium' : 'hover:bg-white/90'
                        }`}
                        style={
                          active
                            ? {
                                backgroundColor: ink.buttonBg,
                                color: ink.buttonText,
                                borderColor: ink.buttonBg,
                              }
                            : {
                                backgroundColor: 'rgba(255,255,255,0.72)',
                                color: ink.primary,
                                borderColor: ink.hairline,
                              }
                        }
                      >
                        <span
                          className="w-2 h-2 rounded-full shrink-0"
                          style={{ backgroundColor: w.color }}
                        />
                        <span>{w.name}</span>
                      </button>
                    );
                  })}

                  {isAddingWord ? (
                    <div className="flex items-center gap-1.5">
                      <input
                        type="text"
                        autoFocus
                        maxLength={16}
                        value={newWordName}
                        onChange={(e) => setNewWordName(e.target.value)}
                        onKeyDown={(e) => {
                          if (e.key === 'Enter') void handleQuickAddWord();
                          if (e.key === 'Escape') {
                            setNewWordName('');
                            setIsAddingWord(false);
                          }
                        }}
                        placeholder="输入心情词"
                        className="px-4 py-1.5 rounded-full text-xs border bg-white/85 focus:outline-none min-w-[110px]"
                        style={{ borderColor: ink.hairline, color: ink.primary }}
                      />
                      <button
                        type="button"
                        aria-label="确认添加心情词"
                        onClick={() => void handleQuickAddWord()}
                        className="p-1.5 rounded-full hover:bg-black/5 cursor-pointer"
                      >
                        <Check size={14} />
                      </button>
                      <button
                        type="button"
                        aria-label="取消添加心情词"
                        onClick={() => {
                          setNewWordName('');
                          setIsAddingWord(false);
                        }}
                        className="p-1.5 rounded-full hover:bg-black/5 opacity-60 cursor-pointer"
                      >
                        <X size={14} />
                      </button>
                    </div>
                  ) : (
                    <button
                      type="button"
                      onClick={() => setIsAddingWord(true)}
                      className="px-4 py-2 rounded-full text-xs tracking-wider border border-dashed opacity-70 hover:opacity-100 flex items-center gap-1.5 cursor-pointer"
                      style={{ borderColor: ink.muted, color: ink.secondary }}
                    >
                      <Plus size={12} /> 添加
                    </button>
                  )}
                </div>
              </div>

              {/* Impact Factors Section */}
              <div className="w-full mb-9">
                <div className="flex items-center justify-between mb-3 px-1">
                  <span
                    className="text-xs tracking-[0.18em] font-medium"
                    style={{ color: ink.secondary }}
                  >
                    影响因素
                  </span>
                </div>

                <div className="flex flex-wrap justify-center gap-2.5">
                  {factors.map((factor) => {
                    const active = selectedFactors.includes(factor.name);
                    return (
                      <button
                        key={factor.id}
                        type="button"
                        onClick={() => toggleFactor(factor.name)}
                        className={`px-4 py-2 rounded-full text-xs tracking-wider transition-all duration-200 border cursor-pointer ${
                          active ? 'shadow-md scale-[1.03] font-medium' : 'hover:bg-white/90'
                        }`}
                        style={
                          active
                            ? {
                                backgroundColor: ink.buttonBg,
                                color: ink.buttonText,
                                borderColor: ink.buttonBg,
                              }
                            : {
                                backgroundColor: 'rgba(255,255,255,0.72)',
                                color: ink.primary,
                                borderColor: ink.hairline,
                              }
                        }
                      >
                        {factor.name}
                      </button>
                    );
                  })}

                  {isAddingFactor ? (
                    <div className="flex items-center gap-1.5">
                      <input
                        type="text"
                        autoFocus
                        maxLength={16}
                        value={newFactorName}
                        onChange={(e) => setNewFactorName(e.target.value)}
                        onKeyDown={(e) => {
                          if (e.key === 'Enter') void handleQuickAddFactor();
                          if (e.key === 'Escape') {
                            setNewFactorName('');
                            setIsAddingFactor(false);
                          }
                        }}
                        placeholder="输入影响因素"
                        className="px-4 py-1.5 rounded-full text-xs border bg-white/85 focus:outline-none min-w-[110px]"
                        style={{ borderColor: ink.hairline, color: ink.primary }}
                      />
                      <button
                        type="button"
                        aria-label="确认添加影响因素"
                        onClick={() => void handleQuickAddFactor()}
                        className="p-1.5 rounded-full hover:bg-black/5 cursor-pointer"
                      >
                        <Check size={14} />
                      </button>
                      <button
                        type="button"
                        aria-label="取消添加影响因素"
                        onClick={() => {
                          setNewFactorName('');
                          setIsAddingFactor(false);
                        }}
                        className="p-1.5 rounded-full hover:bg-black/5 opacity-60 cursor-pointer"
                      >
                        <X size={14} />
                      </button>
                    </div>
                  ) : (
                    <button
                      type="button"
                      onClick={() => setIsAddingFactor(true)}
                      className="px-4 py-2 rounded-full text-xs tracking-wider border border-dashed opacity-70 hover:opacity-100 flex items-center gap-1.5 cursor-pointer"
                      style={{ borderColor: ink.muted, color: ink.secondary }}
                    >
                      <Plus size={12} /> 添加
                    </button>
                  )}
                </div>
              </div>

              {/* Step 2 Bottom Actions */}
              <div className="flex flex-wrap items-center justify-center gap-6">
                <button
                  type="button"
                  onClick={() => setStep('score')}
                  className="min-h-[40px] px-3 text-xs tracking-[0.2em] opacity-65 hover:opacity-100 transition-opacity cursor-pointer"
                  style={{ color: ink.secondary }}
                >
                  返回
                </button>
                <button
                  type="button"
                  disabled={createEntryMutation.isPending || updateEntryMutation.isPending}
                  onClick={() => void handleSaveEntry('full')}
                  className="min-h-[42px] px-6 py-2 rounded-md text-xs tracking-[0.16em] border bg-white/75 hover:bg-white transition-colors cursor-pointer disabled:opacity-40"
                  style={{ borderColor: ink.hairline, color: ink.primary }}
                >
                  直接保存
                </button>
                <button
                  type="button"
                  data-testid="mood-step2-next-btn"
                  onClick={() => {
                    if (!editingEntryId && !occurredAtTouched) {
                      setOccurredAtInput(toDateTimeLocalInputValue());
                    }
                    setStep('write');
                  }}
                  className="min-h-[42px] px-8 py-2 rounded-md text-xs sm:text-sm tracking-[0.18em] shadow-md hover:opacity-90 transition-opacity cursor-pointer"
                  style={{
                    backgroundColor: ink.buttonBg,
                    color: ink.buttonText,
                  }}
                >
                  下一步
                </button>
              </div>
            </div>
          )}

          {/* STEP 3: Frosted Archival Writer + Apple Journal Media Support */}
          {step === 'write' && (
            <div
              data-testid="mood-step-write"
              className="w-full max-w-xl flex flex-col items-center relative z-30"
            >
              <div
                ref={writerCardRef}
                className="w-full relative backdrop-blur-md rounded-[36px] shadow-2xl border overflow-hidden bg-white/86"
                style={{ borderColor: ink.hairline }}
              >
                <MediaDropOverlay visible={isDraggingMedia} variant="glass" />
                {/* Card Meta Header */}
                <div
                  className="px-7 sm:px-9 pt-6 pb-3.5 flex flex-wrap items-center justify-between gap-3 border-b"
                  style={{ borderColor: ink.hairline }}
                >
                  <div className="flex flex-wrap items-center gap-2">
                    <span
                      className="px-2.5 py-1 rounded-full text-xs font-semibold tabular-score"
                      style={{
                        backgroundColor: scoreAccentStyle.bg,
                        color: '#1e293b',
                        border: `1px solid ${scoreAccentStyle.color}55`,
                      }}
                    >
                      {score}{!selectedWords.length && ` · ${descriptor.label}`}
                    </span>
                    {selectedWords.map((w) => (
                      <span
                        key={w}
                        className="text-[11px] font-medium px-2.5 py-0.5 rounded-full bg-stone-100 text-stone-700"
                      >
                        {w}
                      </span>
                    ))}
                    {selectedFactors.map((f) => (
                      <span
                        key={f}
                        className="text-[10px] px-2 py-0.5 rounded-md bg-stone-100/80 text-stone-500"
                      >
                        #{f}
                      </span>
                    ))}
                  </div>

                  <label className="inline-flex items-center gap-1.5 text-[11px] text-stone-500 hover:text-stone-800 transition-colors cursor-pointer">
                    <Clock size={12} />
                    <input
                      type="datetime-local"
                      aria-label="发生时间"
                      value={occurredAtInput}
                      onChange={(e) => {
                        setOccurredAtInput(e.target.value);
                        setOccurredAtTouched(true);
                      }}
                      className="bg-transparent border-none text-[11px] focus:outline-none cursor-pointer tabular-score"
                    />
                  </label>
                </div>

                {/* Scrollable Writer Body + Shared MediaStrip */}
                <div className="px-7 sm:px-9 py-5 max-h-[56vh] overflow-y-auto">
                  <ExpandableText
                    title="心情"
                    label="心情备注"
                    maxLength={50000}
                    autoFocus
                    value={note}
                    onChange={setNote}
                    placeholder="记下此刻的感受或片段（选填）…"
                    className="w-full bg-transparent border-none focus:ring-0 focus:outline-none text-lg font-light min-h-[165px] resize-none leading-relaxed text-stone-800 placeholder:text-stone-400 select-text"
                  />

                  <div className="pt-3 border-t border-stone-200/70">
                    <MediaStrip
                      ownerType="mood_entry"
                      ownerId={activeMediaOwnerId}
                      editable
                      variant="glass"
                      compact
                      intakeScopeRef={writerCardRef}
                      onDraggingFilesChange={setIsDraggingMedia}
                    />
                  </div>
                </div>
              </div>

              {/* Writer Bottom Actions */}
              <div className="flex flex-wrap items-center justify-center gap-6 sm:gap-8 mt-7">
                <button
                  type="button"
                  onClick={() => setStep('score')}
                  className="text-xs tracking-[0.18em] opacity-65 hover:opacity-100 transition-opacity cursor-pointer"
                  style={{ color: ink.secondary }}
                >
                  修改分数
                </button>
                <button
                  type="button"
                  onClick={() => setStep('tags')}
                  className="text-xs tracking-[0.18em] opacity-65 hover:opacity-100 transition-opacity cursor-pointer"
                  style={{ color: ink.secondary }}
                >
                  修改标签
                </button>
                {editingEntryId && (
                  <button
                    type="button"
                    onClick={() => {
                      resetPresentState({ cleanDraftMedia: false });
                      setView('record');
                    }}
                    className="text-xs tracking-[0.18em] opacity-65 hover:opacity-100 transition-opacity cursor-pointer"
                    style={{ color: ink.secondary }}
                  >
                    取消编辑
                  </button>
                )}
                <button
                  type="button"
                  data-testid="mood-submit-btn"
                  disabled={createEntryMutation.isPending || updateEntryMutation.isPending}
                  onClick={() => void handleSaveEntry('full')}
                  className="min-h-[44px] px-9 py-2.5 rounded-md text-xs sm:text-sm tracking-[0.2em] shadow-lg hover:opacity-90 transition-opacity cursor-pointer disabled:opacity-45"
                  style={{
                    backgroundColor: ink.buttonBg,
                    color: ink.buttonText,
                  }}
                >
                  {editingEntryId ? '更新记录' : '保存'}
                </button>
              </div>
            </div>
          )}
        </main>
      )}

      {/* RECORD VIEW: Original 2-Column Scatter Chart + Mood-Internal Stats + Timeline with Media */}
      {isRecordView && (
        <main className="relative z-10 h-full w-full flex flex-col items-center">
          {entriesQuery.isPending ? (
            <p role="status" className="m-auto text-sm text-slate-600">正在读取心情…</p>
          ) : entriesQuery.isError ? (
            <div role="alert" className="m-auto text-sm text-red-800">
              心情记录加载失败
              <button type="button" className="ml-3 rounded-lg border px-3 py-2" onClick={() => void entriesQuery.refetch()}>重试</button>
            </div>
          ) : <EmotionRecord
            initialId={params.entryId}
            initialDay={params.day}
            entries={entries}
            mediaByEntryId={mediaByEntryId}
            deletingId={deletingId}
            onCreate={() => handleSwitchView('present')}
            onEdit={handleEditEntry}
            onDelete={(id) => void handleDeleteEntry(id)}
          />}
        </main>
      )}

      {/* Personal Lexicon Manager Modal */}
      {isManagingLexicon && (
        <LexiconManagerModal
          words={words}
          factors={factors}
          busy={lexiconBusy}
          errorMessage={saveError}
          onClose={() => setIsManagingLexicon(false)}
          onCreateWord={async (input) => {
            await createWordMutation.mutateAsync(input);
          }}
          onUpdateWord={async (input) => {
            await updateWordMutation.mutateAsync(input);
          }}
          onDeleteWord={async (wordId) => {
            await deleteWordMutation.mutateAsync(wordId);
          }}
          onReorderWords={async (orderedIds) => {
            await reorderWordsMutation.mutateAsync(orderedIds);
          }}
          onCreateFactor={async (name) => {
            await createFactorMutation.mutateAsync({ name });
          }}
          onUpdateFactor={async (factorId, name) => {
            await updateFactorMutation.mutateAsync({ factorId, name });
          }}
          onDeleteFactor={async (factorId) => {
            await deleteFactorMutation.mutateAsync(factorId);
          }}
          onReorderFactors={async (orderedIds) => {
            await reorderFactorsMutation.mutateAsync(orderedIds);
          }}
        />
      )}
    </div>
  );
};

export default MoodPage;
