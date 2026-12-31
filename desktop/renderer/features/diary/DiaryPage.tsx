import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import type {
  ConflictResolutionAction,
  DiaryConflictCopyDto,
  DiaryEntryDto,
} from '@bridge/types';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { diaryAdapter } from '@renderer/platform/diaryAdapter';
import { shellAdapter, windowAdapter } from '@renderer/platform/windowAdapter';
import {
  isValidLocalDateKey,
  type PageComponentProps,
} from '@renderer/shared/navigation';
import { useToday } from '@renderer/shared/time';
import {
  invalidateDiaryQueries,
  useAllDiaries,
  useDiarySnapshot,
  useUnresolvedConflicts,
} from './api';
import { DiaryConflictDrawer } from './DiaryConflictDrawer';
import { calculateStreakStats } from './diaryStats';
import { DiaryWorkspace, type DiaryViewMode } from './DiaryWorkspace';
import {
  appendMarkdownBlock,
  windowDiarySessionRegistry,
  type DiaryEditorSession,
  type DiarySessionState,
  type DiarySessionTransport,
} from './editorSession';
import { HeatmapCalendarSidebar } from './HeatmapCalendarSidebar';

export const DiaryPage: React.FC<PageComponentProps<'diary.day'>> = ({ params, nav }) => {
  const queryClient = useQueryClient();
  const status = useBackendStatusStore((s) => s.status);
  const todayKey = useToday();

  const initialDate = isValidLocalDateKey(params.date) ? params.date : todayKey;
  const [selectedDate, setSelectedDate] = useState<string>(initialDate);
  const [mode, setMode] = useState<DiaryViewMode>(params.initialMode ?? 'read');
  const [mobileSidebarOpen, setMobileSidebarOpen] = useState(false);
  const [conflictDrawerOpen, setConflictDrawerOpen] = useState(false);
  const [reconcilingMirror, setReconcilingMirror] = useState(false);
  const [mirrorReconcileWarning, setMirrorReconcileWarning] = useState<string | null>(null);
  const [deleting, setDeleting] = useState(false);
  const [resolvingConflict, setResolvingConflict] = useState(false);
  const [resolutionError, setResolutionError] = useState<string | null>(null);

  const [sessionState, setSessionState] = useState<DiarySessionState | null>(null);
  const activeSessionRef = useRef<DiaryEditorSession | null>(null);
  const reconcileInFlightRef = useRef<string | null>(null);

  // Sync explicit date navigation params (e.g. clicking 2026-12-01 from Report or "Write Today" from Home)
  useEffect(() => {
    if (isValidLocalDateKey(params.date)) {
      const nextDate = params.date;
      setSelectedDate((prev) => (nextDate !== prev ? nextDate : prev));
    }
    if (params.initialMode) {
      setMode(params.initialMode);
    }
  }, [params.date, params.initialMode]);

  const allDiariesQuery = useAllDiaries();
  const snapshotQuery = useDiarySnapshot(selectedDate);
  const allConflictsQuery = useUnresolvedConflicts();
  const dateConflictsQuery = useUnresolvedConflicts(selectedDate);

  const entriesByDate = useMemo(() => {
    const map: Record<string, DiaryEntryDto> = {};
    for (const item of allDiariesQuery.data ?? []) {
      map[item.date] = item;
    }
    return map;
  }, [allDiariesQuery.data]);

  const conflictDates = useMemo(() => {
    const set = new Set<string>();
    for (const copy of allConflictsQuery.data ?? []) {
      if (!copy.is_resolved) set.add(copy.diary_date);
    }
    return set;
  }, [allConflictsQuery.data]);

  const stats = useMemo(
    () => calculateStreakStats(entriesByDate, todayKey),
    [entriesByDate, todayKey],
  );

  // Coalesced mirror reconciliation on open & window focus
  const reconcileDateMirror = useCallback(
    async (dateToCheck: string, force = false) => {
      if (status.state !== 'ready' || !status.mirrorEnabled || !status.instanceId) return;
      if (activeSessionRef.current?.getState().inFlight) return;
      const inFlightKey = `${status.instanceId}:${dateToCheck}`;
      if (reconcileInFlightRef.current === inFlightKey) return;

      reconcileInFlightRef.current = inFlightKey;
      setReconcilingMirror(true);
      try {
        const result = await diaryAdapter.reconcileMirror({
          date: dateToCheck,
          force,
          connectionGen: status.connectionGen,
          expectedInstanceId: status.instanceId,
        });
        const errEntries = Object.entries(result.errors);
        if (errEntries.length > 0) {
          setMirrorReconcileWarning(
            `Markdown 镜像协调存在异常（${errEntries.map(([d, m]) => `${d}: ${m}`).join('；')}）`,
          );
        } else {
          setMirrorReconcileWarning(null);
        }
        const affectedDates = Array.from(
          new Set([dateToCheck, ...Object.keys(result.actions)]),
        );
        invalidateDiaryQueries(queryClient, status.instanceId, affectedDates);
      } catch {
        setMirrorReconcileWarning('触发本地 Markdown 镜像协调失败，可稍后手动重试');
      } finally {
        if (reconcileInFlightRef.current === inFlightKey) {
          reconcileInFlightRef.current = null;
        }
        setReconcilingMirror(false);
      }
    },
    [queryClient, status.connectionGen, status.instanceId, status.mirrorEnabled, status.state],
  );

  useEffect(() => {
    if (status.state === 'ready' && status.mirrorEnabled) {
      void reconcileDateMirror(selectedDate, false);
    }
  }, [selectedDate, status.state, status.mirrorEnabled, reconcileDateMirror]);

  useEffect(() => {
    return windowAdapter.onFocusRevalidate(() => {
      if (status.state === 'ready') {
        void reconcileDateMirror(selectedDate, false);
        invalidateDiaryQueries(queryClient, status.instanceId, selectedDate);
      }
    });
  }, [queryClient, reconcileDateMirror, selectedDate, status.instanceId, status.state]);

  // Bind or create window-scoped DiaryEditorSession when snapshot resolves for selectedDate
  useEffect(() => {
    const snapshot = snapshotQuery.data;
    if (
      !snapshot ||
      status.state !== 'ready' ||
      !status.instanceId ||
      snapshot.date !== selectedDate ||
      snapshot.instanceId !== status.instanceId
    ) {
      activeSessionRef.current = null;
      setSessionState(null);
      return;
    }

    let cancelled = false;
    let unsubscribe: (() => void) | null = null;

    const transport: DiarySessionTransport = {
      getConnectionGen: () => useBackendStatusStore.getState().status.connectionGen,
      saveDiary: (input) => diaryAdapter.save(input),
      deleteDiary: (input) => diaryAdapter.delete(input),
      getSnapshot: (date) => diaryAdapter.getSnapshot(date),
      listConflicts: (p) => diaryAdapter.listConflicts(p),
      resolveConflict: (conflictId, gen, expectedInstanceId) =>
        diaryAdapter.resolveConflict(conflictId, gen, expectedInstanceId),
      saveDraft: (input) => diaryAdapter.saveDraft(input),
      clearDraft: (p) => diaryAdapter.clearDraft(p),
      saveConflictIntent: (intent) => diaryAdapter.saveConflictIntent(intent),
      loadConflictIntent: (p) => diaryAdapter.loadConflictIntent(p),
      clearConflictIntent: (p) => diaryAdapter.clearConflictIntent(p),
      onSaved: (entry) => {
        invalidateDiaryQueries(queryClient, entry.instance_id, entry.date);
      },
      onChanged: (instId, changedDate) => {
        invalidateDiaryQueries(queryClient, instId, changedDate);
      },
    };

    const bind = async () => {
      let existing = windowDiarySessionRegistry.get(snapshot.instanceId, snapshot.date);
      if (!existing) {
        const loadRes = await diaryAdapter
          .loadDraft({ instanceId: snapshot.instanceId, date: snapshot.date })
          .catch(() => ({ status: 'io_error' as const, draft: null, error: '读取本地应急草稿失败' }));
        if (cancelled) return;
        existing = windowDiarySessionRegistry.getOrCreate(snapshot, transport, {
          recoveredDraft: loadRes.status === 'ok' ? loadRes.draft : null,
          draftLoadError:
            loadRes.status === 'corrupted' ||
            loadRes.status === 'decryption_failed' ||
            loadRes.status === 'io_error'
              ? loadRes.error
              : null,
        });
      } else {
        existing.reconcileRemoteSnapshot(snapshot);
      }
      if (cancelled) return;

      activeSessionRef.current = existing;
      setSessionState(existing.getState());
      unsubscribe = existing.subscribe((next) => {
        setSessionState(next);
      });
    };

    void bind();
    return () => {
      cancelled = true;
      unsubscribe?.();
    };
  }, [queryClient, selectedDate, snapshotQuery.data, status.instanceId, status.state]);

  const handleSelectDate = useCallback(
    (nextDate: string) => {
      if (nextDate === selectedDate) return;
      const currentSession = activeSessionRef.current;
      if (currentSession && currentSession.hasUnsavedChanges() && !currentSession.getState().composing) {
        void currentSession.persistEmergencyDraftNow();
        void currentSession.flushSaveNow();
      }
      activeSessionRef.current = null;
      setSessionState(null);
      setMirrorReconcileWarning(null);
      setSelectedDate(nextDate);
      nav.replaceTarget({ targetId: 'diary.day', params: { date: nextDate } });
      const target = entriesByDate[nextDate];
      if (mode === 'edit' && target && target.word_count > 0) {
        setMode('read');
      }
    },
    [entriesByDate, mode, nav, selectedDate],
  );

  const handleDeleteEntry = useCallback(async () => {
    const session = activeSessionRef.current;
    if (!session) return;
    setDeleting(true);
    try {
      const outcome = await session.deleteEntry();
      if (outcome.deleted) {
        setMode('read');
      } else if (outcome.conflict || outcome.preservedExternal) {
        setConflictDrawerOpen(true);
      }
    } finally {
      setDeleting(false);
    }
  }, []);

  const handleResolveOcc = useCallback(
    async (action: 'use_mine' | 'use_latest' | 'append_latest') => {
      const session = activeSessionRef.current;
      if (!session) return;
      const s = session.getState();
      const conflict = s.occConflict;
      const diverged = s.divergedEntry;
      const targetState = conflict ? conflict.current_state : 'active';
      const targetSeq = conflict ? conflict.current_sync_seq : (diverged?.sync_seq ?? s.baseSyncSeq);
      const latestText = conflict?.latest?.content_md ?? diverged?.content_md ?? '';

      let nextText = latestText;
      if (action === 'use_mine') {
        nextText = s.contentMd;
      } else if (action === 'append_latest') {
        nextText = appendMarkdownBlock(s.contentMd, latestText);
      }

      setResolvingConflict(true);
      setResolutionError(null);
      try {
        session.acceptNewBaseline({
          state: targetState,
          syncSeq: targetSeq,
          savedContentMd: latestText,
          nextContentMd: nextText,
        });

        if (action !== 'use_latest') {
          await session.flushSaveNow();
        }
        invalidateDiaryQueries(queryClient, s.instanceId, s.date);
        if (!session.isPausedForConflict()) setConflictDrawerOpen(false);
      } catch (err) {
        setResolutionError(err instanceof Error ? err.message : '保存日记失败，请重试');
      } finally {
        setResolvingConflict(false);
      }
    },
    [queryClient],
  );

  const handleResolveRecoveryConflict = useCallback(
    async (action: 'overwrite_server' | 'append_to_server' | 'keep_server') => {
      const session = activeSessionRef.current;
      if (!session) return;
      setResolvingConflict(true);
      setResolutionError(null);
      try {
        await session.resolveRecoveryConflict(action);
        const st = session.getState();
        invalidateDiaryQueries(queryClient, st.instanceId, st.date);
        if (!session.isPausedForConflict()) {
          setConflictDrawerOpen(false);
        }
      } catch (err) {
        setResolutionError(err instanceof Error ? err.message : '恢复草稿合并失败，请重试');
      } finally {
        setResolvingConflict(false);
      }
    },
    [queryClient],
  );

  // Crash-safe two-phase ConflictCopy resolution delegated to session's serialized write queue
  const handleResolveCopy = useCallback(
    async (copy: DiaryConflictCopyDto, action: ConflictResolutionAction) => {
      const session = activeSessionRef.current;
      if (!session) return;
      setResolvingConflict(true);
      setResolutionError(null);
      try {
        const res = await session.resolveConflictCopy(copy, action);
        if (!res.ok) {
          setResolutionError(res.error ?? '冲突副本处理失败，正文已保护，可安全重试');
          return;
        }
        const remaining = (dateConflictsQuery.data ?? []).filter((c) => c.id !== copy.id);
        if (remaining.length === 0 && !session.isPausedForConflict()) {
          setConflictDrawerOpen(false);
        }
      } finally {
        setResolvingConflict(false);
      }
    },
    [dateConflictsQuery.data],
  );

  const unresolvedForDate = dateConflictsQuery.data ?? [];
  const snapshotErrMsg = snapshotQuery.isError
    ? snapshotQuery.error instanceof Error
      ? snapshotQuery.error.message
      : '读取日记快照失败'
    : null;
  const sessionBound =
    sessionState !== null &&
    sessionState.date === selectedDate &&
    sessionState.instanceId === status.instanceId;

  return (
    <div
      data-testid="diary-page"
      className="lp-theme-editorial @container/diary h-full w-full overflow-hidden flex"
    >
      {/* Desktop Left Heatmap & Streak Rail */}
      <div className="hidden @5xl/diary:block w-[336px] @7xl/diary:w-[356px] shrink-0 h-full">
        <HeatmapCalendarSidebar
          entriesByDate={entriesByDate}
          conflictDates={conflictDates}
          selectedDate={selectedDate}
          todayKey={todayKey}
          stats={stats}
          mirrorEnabled={status.mirrorEnabled}
          reconcilingMirror={reconcilingMirror}
          onSelectDate={handleSelectDate}
          onReconcileMirror={() => void reconcileDateMirror(selectedDate, false)}
        />
      </div>

      {/* Narrow-Viewport Slide-Over Sidebar */}
      {mobileSidebarOpen && (
        <div
          className="fixed inset-0 z-40 @5xl/diary:hidden flex bg-[#2A251F]/40 backdrop-blur-[1px]"
          onClick={(e) => {
            if (e.target === e.currentTarget) setMobileSidebarOpen(false);
          }}
        >
          <div className="w-[86vw] max-w-[336px] h-full shadow-2xl">
            <HeatmapCalendarSidebar
              entriesByDate={entriesByDate}
              conflictDates={conflictDates}
              selectedDate={selectedDate}
              todayKey={todayKey}
              stats={stats}
              mirrorEnabled={status.mirrorEnabled}
              reconcilingMirror={reconcilingMirror}
              onSelectDate={handleSelectDate}
              onReconcileMirror={() => void reconcileDateMirror(selectedDate, false)}
              onCloseMobile={() => setMobileSidebarOpen(false)}
            />
          </div>
        </div>
      )}

      {/* Main Editorial Workspace */}
      <DiaryWorkspace
        dateKey={selectedDate}
        sessionState={sessionBound ? sessionState : null}
        loadingSnapshot={snapshotQuery.isLoading || !sessionBound}
        snapshotError={snapshotErrMsg}
        mirrorWarning={mirrorReconcileWarning}
        unresolvedConflictCount={unresolvedForDate.length}
        mode={mode}
        streakDays={stats.currentStreak}
        deleting={deleting}
        onModeChange={setMode}
        backLabel={nav.backLabel}
        onExit={nav.canGoBack ? nav.goBack : () => nav.selectSpace('mindspace')}
        onContentChange={(next) => activeSessionRef.current?.updateContent(next)}
        onComposingChange={(composing) => activeSessionRef.current?.setComposing(composing)}
        onSaveNow={() => void activeSessionRef.current?.flushSaveNow()}
        onVerifyUnknownCommit={() => void activeSessionRef.current?.verifyUnknownCommit()}
        onDeleteEntry={() => void handleDeleteEntry()}
        onOpenConflictDrawer={() => {
          setResolutionError(null);
          setConflictDrawerOpen(true);
        }}
        onApplyRecoveredDraft={() => {
          const session = activeSessionRef.current;
          if (!session) return;
          session.applyRecoveredDraft();
          if (session.getState().phase === 'recovery_conflict') {
            setConflictDrawerOpen(true);
          } else {
            setMode('edit');
          }
        }}
        onDiscardRecoveredDraft={() => void activeSessionRef.current?.discardRecoveredDraft()}
        onRetrySnapshot={() => void snapshotQuery.refetch()}
        onOpenExternalLink={(url) => void shellAdapter.openExternalSafe(url)}
        onOpenMobileSidebar={() => setMobileSidebarOpen(true)}
        onOpenMood={() => nav.pushTarget({ targetId: 'mindspace.mood', params: {} })}
      />

      <DiaryConflictDrawer
        isOpen={conflictDrawerOpen}
        dateKey={selectedDate}
        currentContentMd={sessionState?.contentMd ?? ''}
        occConflict={sessionState?.occConflict ?? null}
        divergedEntry={sessionState?.divergedEntry ?? null}
        recoveryConflict={sessionState?.recoveryConflict ?? null}
        conflictCopies={unresolvedForDate}
        resolving={resolvingConflict}
        resolutionError={resolutionError}
        onClose={() => setConflictDrawerOpen(false)}
        onResolveOcc={(action) => void handleResolveOcc(action)}
        onResolveRecoveryConflict={(action) => void handleResolveRecoveryConflict(action)}
        onResolveCopy={(copy, action) => void handleResolveCopy(copy, action)}
      />
    </div>
  );
};

export default DiaryPage;
