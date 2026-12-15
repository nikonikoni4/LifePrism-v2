import { DIARY_MAX_CONTENT_CHARS } from '@bridge/schemas';
import type {
  ConflictResolutionAction,
  DiaryConflictCopyDto,
  DiaryConflictIntentDto,
  DiaryConflictIntentSaveAckDto,
  DiaryDeleteOutcomeDto,
  DiaryDeleteRequestDto,
  DiaryDraftClearInputDto,
  DiaryDraftDto,
  DiaryDraftSaveAckDto,
  DiaryDraftSaveInputDto,
  DiarySaveOutcomeDto,
  DiarySaveRequestDto,
  DiarySaveResponseDto,
  DiarySnapshotDto,
  MirrorStatus,
  OccConflictDto,
  ResourceState,
} from '@bridge/types';
import { normalizeLf } from './diaryStats';

export type SavePhase =
  | 'idle'
  | 'dirty'
  | 'saving'
  | 'saved'
  | 'conflict'
  | 'mirror_diverged'
  | 'recovery_conflict'
  | 'unknown_commit'
  | 'instance_mismatch'
  | 'error';

export interface RecoveryDraftConflict {
  draft: DiaryDraftDto;
  serverState: ResourceState;
  serverSyncSeq: number;
  serverContentMd: string;
}

export interface DiarySessionState {
  instanceId: string;
  date: string;
  sessionId: string;
  baseState: ResourceState;
  baseSyncSeq: number;
  savedContentMd: string;
  contentMd: string;
  lastStableContentMd: string;
  revision: number;
  confirmedRevision: number;
  sentRevision: number | null;
  protectedRevision: number;
  protectedByOs: boolean;
  draftError: string | null;
  draftLoadError: string | null;
  phase: SavePhase;
  mirrorStatus: MirrorStatus;
  mirrorError: string | null;
  occConflict: OccConflictDto | null;
  divergedEntry: DiarySaveResponseDto | null;
  recoveryConflict: RecoveryDraftConflict | null;
  errorMessage: string | null;
  inFlight: boolean;
  composing: boolean;
  frozenForQuit: boolean;
  pendingRecoveryDraft: DiaryDraftDto | null;
}

export interface DiarySessionTransport {
  getConnectionGen(): number;
  saveDiary(input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto>;
  deleteDiary?(input: DiaryDeleteRequestDto): Promise<DiaryDeleteOutcomeDto>;
  getSnapshot?(date: string): Promise<DiarySnapshotDto>;
  listConflicts?(params: {
    diaryDate?: string;
    unresolvedOnly?: boolean;
  }): Promise<DiaryConflictCopyDto[]>;
  resolveConflict?(
    conflictId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<DiaryConflictCopyDto>;
  saveDraft(input: DiaryDraftSaveInputDto): Promise<DiaryDraftSaveAckDto>;
  clearDraft(params: DiaryDraftClearInputDto): Promise<{ cleared: boolean }>;
  saveConflictIntent?(
    intent: Omit<DiaryConflictIntentDto, 'updatedAt'>,
  ): Promise<DiaryConflictIntentSaveAckDto>;
  loadConflictIntent?(params: {
    instanceId: string;
    date: string;
    conflictId: string;
  }): Promise<DiaryConflictIntentDto | null>;
  clearConflictIntent?(params: {
    instanceId: string;
    date: string;
    conflictId: string;
  }): Promise<{ cleared: boolean }>;
  onSaved?(entry: DiarySaveResponseDto): void;
  onChanged?(instanceId: string, date: string): void;
}

export interface DiarySessionTimers {
  saveDebounceMs: number;
  saveMaxWaitMs: number;
  draftDebounceMs: number;
  draftMaxWaitMs: number;
}

const DEFAULT_TIMERS: DiarySessionTimers = {
  saveDebounceMs: 800,
  saveMaxWaitMs: 5_000,
  draftDebounceMs: 300,
  draftMaxWaitMs: 2_000,
};

type Listener = (state: DiarySessionState) => void;

/**
 * Append two Markdown bodies cleanly WITHOUT trimming leading/trailing spaces inside lines
 * (preserves indented code blocks, nested lists, and explicit trailing formatting).
 */
export function appendMarkdownBlock(base: string, addition: string): string {
  const normBase = normalizeLf(base);
  const normAdd = normalizeLf(addition);
  if (normBase.length === 0) return normAdd;
  if (normAdd.length === 0) return normBase;
  const sep = normBase.endsWith('\n') ? '\n---\n\n' : '\n\n---\n\n';
  return `${normBase}${sep}${normAdd}`;
}

export async function computeContentSha256(text: string): Promise<string> {
  if (typeof crypto !== 'undefined' && crypto.subtle) {
    const encoded = new TextEncoder().encode(text);
    const buf = await crypto.subtle.digest('SHA-256', encoded);
    return Array.from(new Uint8Array(buf))
      .map((b) => b.toString(16).padStart(2, '0'))
      .join('');
  }
  let h = 0;
  for (let i = 0; i < text.length; i += 1) {
    h = (h * 31 + text.charCodeAt(i)) >>> 0;
  }
  return `fallback-${h.toString(16)}-${text.length}`;
}

export interface ConflictCopyResolutionResult {
  ok: boolean;
  alreadyResolved?: boolean;
  error?: string;
}

export interface DeleteSessionResult {
  ok: boolean;
  deleted: boolean;
  conflict?: boolean;
  preservedExternal?: boolean;
  error?: string;
}

/**
 * Per-(instanceId, date) serialized editing session implementing 05-数据访问与写入保护.md §4–5:
 * - Unified per-date serialized write queue (autosave, delete, and conflict copy resolution never race)
 * - Monotonic revision tracking (correctly handles A -> B in-flight -> undo to A)
 * - Draft recovery preserves original baseline (never silently rebases to newer server sync_seq)
 * - IME composition safety (cancels pending timers, never persists half-composed pinyin)
 * - Strict OCC / mirror-divergence / unknown-commit pause without blind retries
 */
export class DiaryEditorSession {
  private state: DiarySessionState;
  private readonly transport: DiarySessionTransport;
  private readonly timers: DiarySessionTimers;
  private readonly listeners = new Set<Listener>();

  private saveDebounceTimer: ReturnType<typeof setTimeout> | null = null;
  private saveMaxWaitTimer: ReturnType<typeof setTimeout> | null = null;
  private draftDebounceTimer: ReturnType<typeof setTimeout> | null = null;
  private draftMaxWaitTimer: ReturnType<typeof setTimeout> | null = null;

  private writeChain: Promise<void> = Promise.resolve();
  private writeQueueDepth = 0;
  private supersededRecoverySessionId: string | undefined;
  private lastUnknownAttemptContent: string | null = null;
  private lastDraftAttemptedRevision = 0;

  constructor(
    snapshot: DiarySnapshotDto,
    transport: DiarySessionTransport,
    options?: {
      sessionId?: string;
      timers?: Partial<DiarySessionTimers>;
      recoveredDraft?: DiaryDraftDto | null;
      draftLoadError?: string | null;
    },
  ) {
    this.transport = transport;
    this.timers = { ...DEFAULT_TIMERS, ...options?.timers };
    const savedText = snapshot.state === 'active' ? normalizeLf(snapshot.entry.content_md) : '';
    const recovered =
      options?.recoveredDraft &&
      options.recoveredDraft.instanceId === snapshot.instanceId &&
      options.recoveredDraft.date === snapshot.date &&
      normalizeLf(options.recoveredDraft.contentMd) !== savedText
        ? options.recoveredDraft
        : null;

    this.state = {
      instanceId: snapshot.instanceId,
      date: snapshot.date,
      sessionId: options?.sessionId ?? `sess-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`,
      baseState: snapshot.state,
      baseSyncSeq: snapshot.syncSeq,
      savedContentMd: savedText,
      contentMd: savedText,
      lastStableContentMd: savedText,
      revision: 0,
      confirmedRevision: 0,
      sentRevision: null,
      protectedRevision: 0,
      protectedByOs: false,
      draftError: null,
      draftLoadError: options?.draftLoadError ?? null,
      phase: snapshot.state === 'active' ? 'saved' : 'idle',
      mirrorStatus: 'synced',
      mirrorError: null,
      occConflict: null,
      divergedEntry: null,
      recoveryConflict: null,
      errorMessage: null,
      inFlight: false,
      composing: false,
      frozenForQuit: false,
      pendingRecoveryDraft: recovered,
    };
  }

  getState(): DiarySessionState {
    return this.state;
  }

  subscribe(listener: Listener): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  private setState(patch: Partial<DiarySessionState>): void {
    this.state = { ...this.state, ...patch };
    for (const listener of this.listeners) {
      listener(this.state);
    }
  }

  hasUnsavedChanges(): boolean {
    if (this.state.inFlight || this.writeQueueDepth > 0) {
      return true;
    }
    if (this.state.revision !== this.state.confirmedRevision) {
      return true;
    }
    return normalizeLf(this.state.contentMd) !== normalizeLf(this.state.savedContentMd);
  }

  isPausedForConflict(): boolean {
    return (
      this.state.phase === 'conflict' ||
      this.state.phase === 'mirror_diverged' ||
      this.state.phase === 'recovery_conflict' ||
      this.state.phase === 'unknown_commit' ||
      this.state.phase === 'instance_mismatch'
    );
  }

  private enqueueWrite<T>(task: () => Promise<T>): Promise<T> {
    this.writeQueueDepth += 1;
    const run = this.writeChain.catch(() => {}).then(task);
    this.writeChain = run.then(
      () => {
        this.writeQueueDepth = Math.max(0, this.writeQueueDepth - 1);
      },
      () => {
        this.writeQueueDepth = Math.max(0, this.writeQueueDepth - 1);
      },
    );
    return run;
  }

  /**
   * Called when backend snapshot refreshes (e.g. focus revalidate or external sync).
   * Rejects monotonic syncSeq regressions and never overwrites uncommitted user edits.
   */
  reconcileRemoteSnapshot(snapshot: DiarySnapshotDto): void {
    if (snapshot.instanceId !== this.state.instanceId) {
      this.clearAllTimers();
      this.setState({
        phase: 'instance_mismatch',
        errorMessage: '本地数据库实例已变更，当前草稿已隔离保护',
      });
      return;
    }
    if (snapshot.date !== this.state.date) {
      return;
    }
    // Reject late-arriving stale snapshots (P1-04).
    if (snapshot.syncSeq < this.state.baseSyncSeq) {
      return;
    }

    const remoteText = snapshot.state === 'active' ? normalizeLf(snapshot.entry.content_md) : '';
    const sameVersion =
      snapshot.state === this.state.baseState && snapshot.syncSeq === this.state.baseSyncSeq;
    if (sameVersion) {
      return;
    }

    if (
      !this.hasUnsavedChanges() &&
      !this.state.inFlight &&
      this.writeQueueDepth === 0 &&
      !this.isPausedForConflict()
    ) {
      this.setState({
        baseState: snapshot.state,
        baseSyncSeq: snapshot.syncSeq,
        savedContentMd: remoteText,
        contentMd: remoteText,
        lastStableContentMd: remoteText,
        confirmedRevision: this.state.revision,
        phase: snapshot.state === 'active' ? 'saved' : 'idle',
        occConflict: null,
        divergedEntry: null,
        recoveryConflict: null,
        errorMessage: null,
      });
    }
  }

  /**
   * Apply a recovered emergency draft while STRICTLY preserving its original baseline (P0-01).
   * If server version moved or was deleted since the draft was written, enter `recovery_conflict`
   * and forbid automatic PUT until the user explicitly chooses how to reconcile.
   */
  applyRecoveredDraft(): void {
    const draft = this.state.pendingRecoveryDraft;
    if (!draft) return;

    this.clearAllTimers();
    const draftContent = normalizeLf(draft.contentMd);
    const nextRev = Math.max(this.state.revision, draft.revision) + 1;

    const baselineMatches =
      draft.instanceId === this.state.instanceId &&
      draft.date === this.state.date &&
      draft.baseState === this.state.baseState &&
      draft.baseSyncSeq === this.state.baseSyncSeq;

    if (!baselineMatches) {
      const serverDeleted = this.state.baseState === 'deleted';
      this.setState({
        // Keep the draft's ORIGINAL baseline so it can NEVER silently PUT against newer server seq!
        baseState: draft.baseState,
        baseSyncSeq: draft.baseSyncSeq,
        contentMd: draftContent,
        lastStableContentMd: draftContent,
        revision: nextRev,
        protectedRevision: draft.revision,
        protectedByOs: draft.protectedByOs,
        pendingRecoveryDraft: null,
        phase: 'recovery_conflict',
        recoveryConflict: {
          draft,
          serverState: this.state.baseState,
          serverSyncSeq: this.state.baseSyncSeq,
          serverContentMd: this.state.savedContentMd,
        },
        errorMessage: serverDeleted
          ? '该日日记在服务器已被删除，恢复草稿将重新创建日记，请先确认后再保存'
          : '服务器已更新到更高版本，恢复草稿已暂停自动保存，请先对照合并',
      });
      return;
    }

    this.supersededRecoverySessionId = draft.sessionId;
    this.setState({
      baseState: draft.baseState,
      baseSyncSeq: draft.baseSyncSeq,
      contentMd: draftContent,
      lastStableContentMd: draftContent,
      revision: nextRev,
      protectedRevision: draft.revision,
      protectedByOs: draft.protectedByOs,
      pendingRecoveryDraft: null,
      recoveryConflict: null,
      phase: 'dirty',
      errorMessage: null,
    });
    this.scheduleDraftSave();
    this.scheduleAutoSave();
  }

  /**
   * Explicit user resolution of a `recovery_conflict` (including recreating a deleted diary).
   */
  async resolveRecoveryConflict(
    action: 'overwrite_server' | 'append_to_server' | 'keep_server',
  ): Promise<void> {
    const rc = this.state.recoveryConflict;
    if (!rc) return;

    this.clearAllTimers();
    this.supersededRecoverySessionId = rc.draft.sessionId;

    if (action === 'keep_server') {
      const nextRev = this.state.revision + 1;
      const serverText = normalizeLf(rc.serverContentMd);
      this.setState({
        baseState: rc.serverState,
        baseSyncSeq: rc.serverSyncSeq,
        savedContentMd: serverText,
        contentMd: serverText,
        lastStableContentMd: serverText,
        revision: nextRev,
        confirmedRevision: nextRev,
        recoveryConflict: null,
        errorMessage: null,
        phase: rc.serverState === 'active' ? 'saved' : 'idle',
      });
      await this.transport
        .clearDraft({
          instanceId: rc.draft.instanceId,
          date: rc.draft.date,
          sessionId: rc.draft.sessionId,
          force: true,
        })
        .catch(() => {});
      return;
    }

    const nextText =
      action === 'append_to_server' && rc.serverState === 'active'
        ? appendMarkdownBlock(rc.serverContentMd, this.state.contentMd)
        : normalizeLf(this.state.contentMd);
    const nextRev = this.state.revision + 1;

    this.setState({
      baseState: rc.serverState,
      baseSyncSeq: rc.serverSyncSeq,
      savedContentMd: normalizeLf(rc.serverContentMd),
      contentMd: nextText,
      lastStableContentMd: nextText,
      revision: nextRev,
      recoveryConflict: null,
      errorMessage: null,
      phase: 'dirty',
    });
    await this.persistEmergencyDraftNow();
    await this.flushSaveNow();
  }

  async discardRecoveredDraft(): Promise<void> {
    const draft = this.state.pendingRecoveryDraft;
    this.setState({ pendingRecoveryDraft: null });
    if (draft) {
      this.supersededRecoverySessionId = draft.sessionId;
      await this.transport
        .clearDraft({
          instanceId: draft.instanceId,
          date: draft.date,
          sessionId: draft.sessionId,
          maxRevision: draft.revision,
          force: true,
        })
        .catch(() => {});
    }
  }

  setComposing(composing: boolean): void {
    if (this.state.composing === composing) return;
    if (composing) {
      // Immediately cancel pending timers so pre-composition timer cannot flush half-composed pinyin!
      this.clearAllTimers();
      this.setState({ composing: true });
      return;
    }
    const stable = normalizeLf(this.state.contentMd);
    this.setState({ composing: false, lastStableContentMd: stable });
    if (this.hasUnsavedChanges() && !this.isPausedForConflict() && !this.state.frozenForQuit) {
      this.scheduleDraftSave();
      this.scheduleAutoSave();
    }
  }

  updateContent(nextContent: string): void {
    if (this.state.frozenForQuit) return;
    const normalized = normalizeLf(nextContent);
    if (normalized === this.state.contentMd) return;
    const nextRev = this.state.revision + 1;
    const paused = this.isPausedForConflict();

    // IMPORTANT (P0-01 / DS-03): NEVER clear pendingRecoveryDraft when user types before deciding!
    this.setState({
      contentMd: normalized,
      lastStableContentMd: this.state.composing ? this.state.lastStableContentMd : normalized,
      revision: nextRev,
      phase: paused ? this.state.phase : 'dirty',
      errorMessage: paused ? this.state.errorMessage : null,
    });

    if (!this.state.composing) {
      // If an unresolved recovery draft still exists, do NOT clobber its disk file until user decides.
      if (!this.state.pendingRecoveryDraft) {
        this.scheduleDraftSave();
      }
      if (!paused) {
        this.scheduleAutoSave();
      }
    }
  }

  /**
   * Re-bind baseline after user explicitly reviewed an OCC conflict or remote divergence.
   */
  acceptNewBaseline(params: {
    state: ResourceState;
    syncSeq: number;
    savedContentMd: string;
    nextContentMd: string;
  }): void {
    const nextRev = this.state.revision + 1;
    const normalizedNext = normalizeLf(params.nextContentMd);
    const normalizedSaved = normalizeLf(params.savedContentMd);
    const matchesSaved = normalizedNext === normalizedSaved;
    this.clearAllTimers();
    this.lastUnknownAttemptContent = null;
    this.setState({
      baseState: params.state,
      baseSyncSeq: params.syncSeq,
      savedContentMd: normalizedSaved,
      contentMd: normalizedNext,
      lastStableContentMd: normalizedNext,
      revision: nextRev,
      confirmedRevision: matchesSaved ? nextRev : this.state.confirmedRevision,
      occConflict: null,
      divergedEntry: null,
      recoveryConflict: null,
      errorMessage: null,
      phase: matchesSaved ? (params.state === 'active' ? 'saved' : 'idle') : 'dirty',
    });
    if (!matchesSaved) {
      this.scheduleDraftSave();
    } else {
      void this.transport
        .clearDraft({
          instanceId: this.state.instanceId,
          date: this.state.date,
          sessionId: this.state.sessionId,
          maxRevision: nextRev,
        })
        .catch(() => {});
    }
  }

  /**
   * Verify whether a previously `unknown_commit` save actually landed on the backend.
   */
  async verifyUnknownCommit(): Promise<void> {
    if (!this.transport.getSnapshot) {
      this.setState({ phase: 'dirty', errorMessage: null });
      return;
    }
    await this.enqueueWrite(async () => {
      let snap: DiarySnapshotDto;
      try {
        snap = await this.transport.getSnapshot!(this.state.date);
      } catch {
        this.setState({
          errorMessage: '仍无法连接本地服务以核实上次写入，本地草稿继续保留',
        });
        return;
      }

      if (snap.instanceId !== this.state.instanceId) {
        this.setState({
          phase: 'instance_mismatch',
          errorMessage: '本地数据库实例已变更，草稿已隔离保护',
        });
        return;
      }

      const remoteText = snap.state === 'active' ? normalizeLf(snap.entry.content_md) : '';
      if (
        snap.state === 'active' &&
        this.lastUnknownAttemptContent !== null &&
        remoteText === this.lastUnknownAttemptContent
      ) {
        const moreEdits = normalizeLf(this.state.contentMd) !== remoteText;
        this.lastUnknownAttemptContent = null;
        this.setState({
          baseState: 'active',
          baseSyncSeq: snap.syncSeq,
          savedContentMd: remoteText,
          confirmedRevision: moreEdits ? this.state.confirmedRevision : this.state.revision,
          phase: moreEdits ? 'dirty' : 'saved',
          errorMessage: null,
        });
        if (!moreEdits) {
          await this.transport
            .clearDraft({
              instanceId: this.state.instanceId,
              date: this.state.date,
              sessionId: this.state.sessionId,
              maxRevision: this.state.revision,
            })
            .catch(() => {});
        }
        this.transport.onChanged?.(this.state.instanceId, this.state.date);
        return;
      }

      if (snap.state === this.state.baseState && snap.syncSeq === this.state.baseSyncSeq) {
        // Prior write never committed; safe to retry on original baseline.
        this.lastUnknownAttemptContent = null;
        this.setState({ phase: 'dirty', errorMessage: null });
        return;
      }

      // Server moved to a different version -> surface OCC conflict for manual review.
      this.lastUnknownAttemptContent = null;
      this.setState({
        phase: 'conflict',
        occConflict: {
          resource_type: 'diary',
          resource_id: this.state.date,
          instance_id: snap.instanceId,
          expected_state: this.state.baseState,
          expected_sync_seq: this.state.baseSyncSeq,
          expected_instance_id: this.state.instanceId,
          current_state: snap.state,
          current_sync_seq: snap.syncSeq,
          deleted_at: snap.state === 'active' ? null : snap.deletedAt,
          latest: snap.state === 'active' ? snap.entry : null,
        },
        errorMessage: '核实发现服务器正文已变更为其他版本，请对照处理',
      });
    });
  }

  private scheduleDraftSave(): void {
    if (this.state.composing || this.state.frozenForQuit) return;
    if (this.draftDebounceTimer) {
      clearTimeout(this.draftDebounceTimer);
    }
    this.draftDebounceTimer = setTimeout(() => {
      this.draftDebounceTimer = null;
      this.clearDraftMaxTimer();
      void this.persistEmergencyDraftNow();
    }, this.timers.draftDebounceMs);

    if (!this.draftMaxWaitTimer) {
      this.draftMaxWaitTimer = setTimeout(() => {
        this.draftMaxWaitTimer = null;
        if (this.draftDebounceTimer) {
          clearTimeout(this.draftDebounceTimer);
          this.draftDebounceTimer = null;
        }
        void this.persistEmergencyDraftNow();
      }, this.timers.draftMaxWaitMs);
    }
  }

  private scheduleAutoSave(): void {
    if (this.isPausedForConflict() || this.state.composing || this.state.frozenForQuit) return;
    if (this.saveDebounceTimer) {
      clearTimeout(this.saveDebounceTimer);
    }
    this.saveDebounceTimer = setTimeout(() => {
      this.saveDebounceTimer = null;
      this.clearSaveMaxTimer();
      if (!this.state.inFlight) {
        void this.flushSaveNow();
      }
    }, this.timers.saveDebounceMs);

    if (!this.saveMaxWaitTimer) {
      this.saveMaxWaitTimer = setTimeout(() => {
        this.saveMaxWaitTimer = null;
        if (this.saveDebounceTimer) {
          clearTimeout(this.saveDebounceTimer);
          this.saveDebounceTimer = null;
        }
        if (!this.state.inFlight) {
          void this.flushSaveNow();
        }
      }, this.timers.saveMaxWaitMs);
    }
  }

  async persistEmergencyDraftNow(): Promise<boolean> {
    if (this.state.composing) {
      // Never persist half-composed IME text (P1-03 / LC-03).
      return true;
    }
    if (!this.hasUnsavedChanges()) {
      return true;
    }
    if (this.state.pendingRecoveryDraft) {
      // Preserve unresolved recovery draft on disk until user explicitly decides.
      return false;
    }

    const snap = this.state;
    const textToProtect = normalizeLf(snap.lastStableContentMd);
    this.lastDraftAttemptedRevision = Math.max(this.lastDraftAttemptedRevision, snap.revision);

    let ack: DiaryDraftSaveAckDto;
    try {
      ack = await this.transport.saveDraft({
        instanceId: snap.instanceId,
        date: snap.date,
        sessionId: snap.sessionId,
        revision: snap.revision,
        contentMd: textToProtect,
        baseState: snap.baseState,
        baseSyncSeq: snap.baseSyncSeq,
        supersedeSessionId: this.supersededRecoverySessionId,
      });
    } catch {
      this.setState({
        draftError: '写入加密应急草稿时通信异常，请勿关闭窗口',
      });
      return false;
    }

    if (ack.saved && ack.protectedByOs) {
      this.setState({
        protectedRevision: Math.max(this.state.protectedRevision, ack.revision),
        protectedByOs: true,
        draftError: null,
      });
      return true;
    }

    this.setState({
      protectedByOs: false,
      draftError: ack.error ?? '无法加密保护应急草稿，请勿关闭窗口',
    });
    return false;
  }

  private async runSingleSaveAttempt(): Promise<boolean> {
    if (this.isPausedForConflict() || this.state.composing) {
      return false;
    }
    const contentAtSend = normalizeLf(this.state.contentMd);
    const savedNorm = normalizeLf(this.state.savedContentMd);

    // If user undid back to exact savedContentMd and no write is in flight, confirm clean & clear stale draft!
    if (contentAtSend === savedNorm) {
      const revNow = this.state.revision;
      this.setState({
        confirmedRevision: revNow,
        phase: this.state.baseState === 'active' ? 'saved' : 'idle',
        errorMessage: null,
      });
      if (this.state.protectedRevision > 0 || this.lastDraftAttemptedRevision > 0) {
        await this.transport
          .clearDraft({
            instanceId: this.state.instanceId,
            date: this.state.date,
            sessionId: this.state.sessionId,
            maxRevision: revNow,
          })
          .catch(() => {});
      }
      return false;
    }

    // Don't auto-create a brand-new completely empty diary if it doesn't exist yet.
    if (this.state.baseState === 'absent' && contentAtSend.trim().length === 0) {
      this.setState({ confirmedRevision: this.state.revision, phase: 'idle' });
      return false;
    }

    // Proactive content length guardrail before hitting IPC schema rejection (P1-03).
    if (contentAtSend.length > DIARY_MAX_CONTENT_CHARS) {
      this.setState({
        phase: 'error',
        errorMessage: `单篇日记正文超出上限（${DIARY_MAX_CONTENT_CHARS.toLocaleString()} 字），请精简后再保存`,
      });
      await this.persistEmergencyDraftNow();
      return false;
    }

    const revisionAtSend = this.state.revision;
    const baseStateAtSend = this.state.baseState;
    const baseSyncSeqAtSend = this.state.baseSyncSeq;
    const instanceIdAtSend = this.state.instanceId;
    const connectionGenAtSend = this.transport.getConnectionGen();

    this.setState({
      inFlight: true,
      sentRevision: revisionAtSend,
      phase: 'saving',
      errorMessage: null,
    });

    let outcome: DiarySaveOutcomeDto;
    try {
      outcome = await this.transport.saveDiary({
        date: this.state.date,
        contentMd: contentAtSend,
        expectedState: baseStateAtSend,
        expectedSyncSeq: baseSyncSeqAtSend,
        expectedInstanceId: instanceIdAtSend,
        connectionGen: connectionGenAtSend,
      });
    } catch {
      this.setState({
        inFlight: false,
        sentRevision: null,
        phase: 'unknown_commit',
        errorMessage: '保存通信中断，提交结果未知；本地草稿已保留，请先核实状态',
      });
      this.lastUnknownAttemptContent = contentAtSend;
      await this.persistEmergencyDraftNow();
      return false;
    }

    if (outcome.ok) {
      const entry = outcome.entry;
      const returnedNormalized = normalizeLf(entry.content_md);

      if (returnedNormalized !== contentAtSend) {
        this.setState({
          inFlight: false,
          sentRevision: null,
          phase: 'mirror_diverged',
          divergedEntry: entry,
          mirrorStatus: entry.mirror_status,
          mirrorError: entry.mirror_error ?? null,
          errorMessage: '保存期间外部 Markdown 镜像变更了正文，请对照后再继续',
        });
        await this.persistEmergencyDraftNow();
        return false;
      }

      const moreEditsArrived = this.state.revision > revisionAtSend;
      this.lastUnknownAttemptContent = null;
      this.setState({
        inFlight: false,
        sentRevision: null,
        baseState: 'active',
        baseSyncSeq: entry.sync_seq,
        savedContentMd: returnedNormalized,
        confirmedRevision: revisionAtSend,
        mirrorStatus: entry.mirror_status,
        mirrorError: entry.mirror_error ?? null,
        occConflict: null,
        divergedEntry: null,
        errorMessage: null,
        phase: moreEditsArrived ? 'dirty' : 'saved',
      });

      await this.transport
        .clearDraft({
          instanceId: instanceIdAtSend,
          date: this.state.date,
          sessionId: this.state.sessionId,
          maxRevision: revisionAtSend,
        })
        .catch(() => {});
      this.transport.onSaved?.(entry);

      if (moreEditsArrived) {
        // When quitting, drain immediately; during active typing, reschedule debounce so we batch edits.
        if (this.state.frozenForQuit) {
          return true;
        }
        if (!this.state.composing) {
          this.scheduleAutoSave();
        }
      }
      return false;
    }

    if (outcome.kind === 'conflict') {
      if (
        outcome.conflict.instance_id === instanceIdAtSend &&
        outcome.conflict.current_state === 'active' &&
        outcome.conflict.latest &&
        normalizeLf(outcome.conflict.latest.content_md) === contentAtSend
      ) {
        const latest = outcome.conflict.latest;
        const moreEdits = this.state.revision > revisionAtSend;
        this.setState({
          inFlight: false,
          sentRevision: null,
          baseState: 'active',
          baseSyncSeq: latest.sync_seq,
          savedContentMd: contentAtSend,
          confirmedRevision: revisionAtSend,
          occConflict: null,
          phase: moreEdits ? 'dirty' : 'saved',
        });
        await this.transport
          .clearDraft({
            instanceId: instanceIdAtSend,
            date: this.state.date,
            sessionId: this.state.sessionId,
            maxRevision: revisionAtSend,
          })
          .catch(() => {});
        if (moreEdits) {
          if (this.state.frozenForQuit) {
            return true;
          }
          if (!this.state.composing) {
            this.scheduleAutoSave();
          }
        }
        return false;
      }

      this.setState({
        inFlight: false,
        sentRevision: null,
        phase: 'conflict',
        occConflict: outcome.conflict,
        errorMessage: outcome.detail,
      });
      await this.persistEmergencyDraftNow();
      return false;
    }

    if (outcome.kind === 'instance_mismatch') {
      this.setState({
        inFlight: false,
        sentRevision: null,
        phase: 'instance_mismatch',
        errorMessage: outcome.detail,
      });
      await this.persistEmergencyDraftNow();
      return false;
    }

    if (outcome.kind === 'unknown') {
      this.lastUnknownAttemptContent = contentAtSend;
      this.setState({
        inFlight: false,
        sentRevision: null,
        phase: 'unknown_commit',
        errorMessage: outcome.detail || '写入结果未知，已暂停自动重试以防覆盖，请核实后重试',
      });
      await this.persistEmergencyDraftNow();
      return false;
    }

    this.setState({
      inFlight: false,
      sentRevision: null,
      phase: 'error',
      errorMessage: outcome.detail,
    });
    await this.persistEmergencyDraftNow();
    return false;
  }

  async flushSaveNow(): Promise<void> {
    this.clearSaveTimers();
    if (this.isPausedForConflict() || this.state.composing) {
      return;
    }
    await this.enqueueWrite(async () => {
      let guard = 0;
      while (guard < 8) {
        guard += 1;
        const shouldContinue = await this.runSingleSaveAttempt();
        if (!shouldContinue) break;
      }
    });
  }

  /**
   * Serialized OCC-protected delete (P0-03 / DS-10):
   * - Shares the per-date write queue with autosave
   * - Checks `deleted === true` & `resource_state === 'deleted'` before clearing text
   * - Preserves edits typed while delete was in-flight
   * - Refetches authoritative server text if backend kept external Markdown edits (`deleted === false`)
   */
  async deleteEntry(): Promise<DeleteSessionResult> {
    if (!this.transport.deleteDiary) {
      return { ok: false, deleted: false, error: '当前传输层未提供删除能力' };
    }
    this.clearSaveTimers();

    return this.enqueueWrite(async (): Promise<DeleteSessionResult> => {
      const revisionAtSend = this.state.revision;
      const baseStateAtSend = this.state.baseState;
      const baseSyncSeqAtSend = this.state.baseSyncSeq;
      const instanceIdAtSend = this.state.instanceId;
      const connectionGenAtSend = this.transport.getConnectionGen();

      this.setState({ inFlight: true, errorMessage: null });

      let outcome: DiaryDeleteOutcomeDto;
      try {
        outcome = await this.transport.deleteDiary!({
          date: this.state.date,
          expectedState: baseStateAtSend,
          expectedSyncSeq: baseSyncSeqAtSend,
          expectedInstanceId: instanceIdAtSend,
          connectionGen: connectionGenAtSend,
        });
      } catch {
        this.setState({
          inFlight: false,
          phase: 'unknown_commit',
          errorMessage: '删除请求通信异常，结果待核实',
        });
        return { ok: false, deleted: false, error: '删除请求通信异常，结果待核实' };
      }

      if (outcome.ok) {
        const res = outcome.result;
        if (res.deleted && res.resource_state === 'deleted') {
          const moreEditsArrived = this.state.revision > revisionAtSend;
          if (moreEditsArrived) {
            // Preserve user's newer edits typed while delete was in flight!
            this.setState({
              inFlight: false,
              baseState: 'deleted',
              baseSyncSeq: res.sync_seq,
              savedContentMd: '',
              phase: 'dirty',
              occConflict: null,
              divergedEntry: null,
              errorMessage: null,
            });
            this.scheduleDraftSave();
            this.scheduleAutoSave();
          } else {
            this.clearAllTimers();
            this.setState({
              inFlight: false,
              baseState: 'deleted',
              baseSyncSeq: res.sync_seq,
              savedContentMd: '',
              contentMd: '',
              lastStableContentMd: '',
              confirmedRevision: revisionAtSend,
              phase: 'idle',
              occConflict: null,
              divergedEntry: null,
              recoveryConflict: null,
              errorMessage: null,
              pendingRecoveryDraft: null,
            });
            await this.transport
              .clearDraft({
                instanceId: instanceIdAtSend,
                date: this.state.date,
                sessionId: this.state.sessionId,
                maxRevision: revisionAtSend,
              })
              .catch(() => {});
          }
          this.transport.onChanged?.(instanceIdAtSend, this.state.date);
          return { ok: true, deleted: true };
        }

        // Backend returned HTTP 200 with deleted=false (e.g. external .md edit beat delete!).
        // NEVER clear content to empty at the new sync_seq — refetch authoritative snapshot!
        let freshSnap: DiarySnapshotDto | null = null;
        if (this.transport.getSnapshot) {
          freshSnap = await this.transport.getSnapshot(this.state.date).catch(() => null);
        }
        if (freshSnap && freshSnap.state === 'active') {
          const freshText = normalizeLf(freshSnap.entry.content_md);
          this.setState({
            inFlight: false,
            baseState: 'active',
            baseSyncSeq: freshSnap.syncSeq,
            savedContentMd: freshText,
            contentMd: this.state.revision > revisionAtSend ? this.state.contentMd : freshText,
            lastStableContentMd:
              this.state.revision > revisionAtSend ? this.state.lastStableContentMd : freshText,
            confirmedRevision:
              this.state.revision > revisionAtSend ? this.state.confirmedRevision : this.state.revision,
            phase: 'mirror_diverged',
            divergedEntry: {
              ...freshSnap.entry,
              mirror_status: res.mirror_status,
              mirror_error_code: res.mirror_error_code ?? null,
              mirror_error: res.mirror_error ?? null,
            },
            errorMessage: '删除期间外部 Markdown 文件产生了新内容，后端已保留最新版本',
          });
        } else {
          this.setState({
            inFlight: false,
            phase: 'error',
            errorMessage: '删除未生效，后端仍保留了当日日记，请刷新核对后再操作',
          });
        }
        this.transport.onChanged?.(instanceIdAtSend, this.state.date);
        return {
          ok: true,
          deleted: false,
          preservedExternal: true,
          error: '删除期间外部 Markdown 文件产生了新内容，后端已保留最新版本',
        };
      }

      if (outcome.kind === 'conflict') {
        this.setState({
          inFlight: false,
          phase: 'conflict',
          occConflict: outcome.conflict,
          errorMessage: outcome.detail,
        });
        return { ok: false, deleted: false, conflict: true, error: outcome.detail };
      }

      if (outcome.kind === 'instance_mismatch') {
        this.setState({
          inFlight: false,
          phase: 'instance_mismatch',
          errorMessage: outcome.detail,
        });
        return { ok: false, deleted: false, error: outcome.detail };
      }

      this.setState({
        inFlight: false,
        phase: outcome.kind === 'unknown' ? 'unknown_commit' : 'error',
        errorMessage: outcome.detail,
      });
      return { ok: false, deleted: false, error: outcome.detail };
    });
  }

  /**
   * Crash-safe two-phase ConflictCopy resolution per 05-数据访问与写入保护.md §5.2 (P0-02 / DS-08, DS-09):
   * - Serialized on the same per-date write queue
   * - Loads unfinished intent for (instanceId, date, conflictId) before any mutation
   * - Refetches authoritative server snapshot & conflict copies
   * - Never double-appends if target content is already committed on server
   * - Verifies PUT returned exact targetContentMd before persisting main_confirmed
   * - Requires main_confirmed encrypted persistence to succeed before calling resolveConflict()
   */
  async resolveConflictCopy(
    copy: DiaryConflictCopyDto,
    action: ConflictResolutionAction,
  ): Promise<ConflictCopyResolutionResult> {
    if (
      !this.transport.getSnapshot ||
      !this.transport.listConflicts ||
      !this.transport.resolveConflict ||
      !this.transport.saveConflictIntent ||
      !this.transport.loadConflictIntent ||
      !this.transport.clearConflictIntent
    ) {
      return { ok: false, error: '冲突副本解决所需传输接口不完整' };
    }

    this.clearSaveTimers();

    return this.enqueueWrite(async (): Promise<ConflictCopyResolutionResult> => {
      const instanceId = this.state.instanceId;
      const date = this.state.date;
      const connectionGen = this.transport.getConnectionGen();

      // Step 1: For keep_current, ensure any local unsaved text is durably committed first!
      if (
        action === 'keep_current' &&
        normalizeLf(this.state.contentMd) !== normalizeLf(this.state.savedContentMd)
      ) {
        await this.runSingleSaveAttempt();
        if (
          this.isPausedForConflict() ||
          normalizeLf(this.state.contentMd) !== normalizeLf(this.state.savedContentMd)
        ) {
          return {
            ok: false,
            error: '当前编辑器仍有未提交的修改，请先成功保存主正文后再解决冲突副本',
          };
        }
      }

      // Step 2: Load any unfinished intent from a previously interrupted attempt
      const existingIntent = await this.transport
        .loadConflictIntent!({ instanceId, date, conflictId: copy.id })
        .catch(() => null);

      // Step 3: Re-fetch authoritative server snapshot AND authoritative conflict copy
      let authSnap: DiarySnapshotDto;
      let authCopies: DiaryConflictCopyDto[];
      try {
        [authSnap, authCopies] = await Promise.all([
          this.transport.getSnapshot!(date),
          this.transport.listConflicts!({ diaryDate: date, unresolvedOnly: false }),
        ]);
      } catch {
        return { ok: false, error: '无法从本地后端核实最新主文与冲突副本，已中止解决操作' };
      }

      if (authSnap.instanceId !== instanceId) {
        this.setState({
          phase: 'instance_mismatch',
          errorMessage: '本地数据库实例已变更，已中止冲突处理',
        });
        return { ok: false, error: '本地数据库实例已变更，已中止冲突处理' };
      }

      const liveCopy = authCopies.find((c) => c.id === copy.id);
      if (!liveCopy || liveCopy.is_resolved) {
        await this.transport
          .clearConflictIntent!({ instanceId, date, conflictId: copy.id })
          .catch(() => {});
        this.transport.onChanged?.(instanceId, date);
        return { ok: true, alreadyResolved: true };
      }

      if (liveCopy.content_hash !== copy.content_hash) {
        return { ok: false, error: '冲突副本内容摘要已发生变化，请刷新后重新对照' };
      }

      const serverBody = authSnap.state === 'active' ? normalizeLf(authSnap.entry.content_md) : '';
      const copyBody = normalizeLf(liveCopy.content_md);

      // Step 4: Determine authoritative target content (resume unfinished intent if present!)
      const hasMatchingIntent =
        existingIntent !== null &&
        existingIntent.conflictId === liveCopy.id &&
        existingIntent.conflictContentHash === liveCopy.content_hash;

      const effectiveAction: ConflictResolutionAction = hasMatchingIntent
        ? existingIntent.action
        : action;
      const targetContent = hasMatchingIntent
        ? normalizeLf(existingIntent.targetContentMd)
        : effectiveAction === 'keep_current'
          ? serverBody
          : effectiveAction === 'overwrite'
            ? copyBody
            : appendMarkdownBlock(serverBody, copyBody);
      const targetHash = hasMatchingIntent
        ? existingIntent.targetContentHash
        : await computeContentSha256(targetContent);

      const serverAlreadyMatchesTarget =
        authSnap.state === 'active' && serverBody === targetContent;

      // If previous attempt reached main_confirmed yet server body now diverges, refuse blind overwrite/resolve!
      if (
        hasMatchingIntent &&
        existingIntent.stage === 'main_confirmed' &&
        effectiveAction !== 'keep_current' &&
        !serverAlreadyMatchesTarget
      ) {
        return {
          ok: false,
          error: '上次合并主文后服务器内容又发生了外部变化，已停止自动标记解决，请先刷新对照',
        };
      }

      // Step 5: Persist `planned` intent BEFORE any mutation (MUST succeed & encrypted!)
      if (!hasMatchingIntent) {
        const plannedAck = await this.transport
          .saveConflictIntent!({
            instanceId,
            date,
            conflictId: liveCopy.id,
            conflictContentHash: liveCopy.content_hash,
            action: effectiveAction,
            baseState: authSnap.state,
            baseSyncSeq: authSnap.syncSeq,
            targetContentMd: targetContent,
            targetContentHash: targetHash,
            stage: 'planned',
            confirmedSyncSeq: null,
          })
          .catch(() => ({ saved: false, protectedByOs: false, error: '意图保存失败' }));

        if (!plannedAck.saved || !plannedAck.protectedByOs) {
          return {
            ok: false,
            error:
              plannedAck.error ??
              '无法加密持久化冲突处理意图，已停止写入以避免中断后重复追加',
          };
        }
      }

      // Step 6: Commit target body if needed (skip PUT completely if server already matches target!)
      let confirmedSeq = authSnap.syncSeq;
      if (effectiveAction !== 'keep_current') {
        if (!serverAlreadyMatchesTarget) {
          const saveRes = await this.transport
            .saveDiary({
              date,
              contentMd: targetContent,
              expectedState: authSnap.state,
              expectedSyncSeq: authSnap.syncSeq,
              expectedInstanceId: instanceId,
              connectionGen,
            })
            .catch((): DiarySaveOutcomeDto => ({
              ok: false,
              kind: 'unknown',
              code: 'TRANSPORT_ERROR',
              detail: '写入合并正文时连接中断，请重试以核实是否已生效',
            }));

          if (!saveRes.ok) {
            return {
              ok: false,
              error: saveRes.detail || '写入合并后正文失败，冲突副本尚未标记解决',
            };
          }

          const returnedNorm = normalizeLf(saveRes.entry.content_md);
          if (returnedNorm !== targetContent) {
            // Backend external mirror reconciliation altered final body -> DO NOT resolve conflict copy!
            this.setState({
              baseState: 'active',
              baseSyncSeq: saveRes.entry.sync_seq,
              savedContentMd: returnedNorm,
              phase: 'mirror_diverged',
              divergedEntry: saveRes.entry,
              errorMessage: '合并写入期间外部 Markdown 镜像修改了正文，冲突副本保持未解决状态',
            });
            return {
              ok: false,
              error: '合并写入期间外部 Markdown 镜像修改了正文，未标记冲突副本为已解决',
            };
          }

          confirmedSeq = saveRes.entry.sync_seq;
          this.acceptNewBaseline({
            state: 'active',
            syncSeq: saveRes.entry.sync_seq,
            savedContentMd: returnedNorm,
            nextContentMd: returnedNorm,
          });
        } else {
          // Server already matches targetContent -> sync session baseline without re-PUTting!
          this.acceptNewBaseline({
            state: 'active',
            syncSeq: authSnap.syncSeq,
            savedContentMd: serverBody,
            nextContentMd: serverBody,
          });
        }

        // Step 7: Persist `main_confirmed` intent BEFORE calling resolveConflict() — MUST succeed!
        const confirmedAck = await this.transport
          .saveConflictIntent!({
            instanceId,
            date,
            conflictId: liveCopy.id,
            conflictContentHash: liveCopy.content_hash,
            action: effectiveAction,
            baseState: authSnap.state,
            baseSyncSeq: authSnap.syncSeq,
            targetContentMd: targetContent,
            targetContentHash: targetHash,
            stage: 'main_confirmed',
            confirmedSyncSeq: confirmedSeq,
          })
          .catch(() => ({ saved: false, protectedByOs: false, error: '确认阶段意图落盘失败' }));

        if (!confirmedAck.saved || !confirmedAck.protectedByOs) {
          return {
            ok: false,
            error:
              confirmedAck.error ??
              '合并正文已写入，但未能加密保存确认阶段意图；为防止状态不一致暂未标记副本解决，可安全重试',
          };
        }
      }

      // Step 8: Mark the exact conflict copy resolved
      try {
        await this.transport.resolveConflict!(liveCopy.id, connectionGen, instanceId);
      } catch (err) {
        return {
          ok: false,
          error:
            err instanceof Error
              ? err.message
              : '标记冲突副本已解决失败，主正文与恢复意图已保留，重试不会重复追加',
        };
      }

      // Step 9: Clear intent ONLY after backend resolution succeeded
      await this.transport
        .clearConflictIntent!({ instanceId, date, conflictId: liveCopy.id })
        .catch(() => {});
      this.transport.onChanged?.(instanceId, date);
      return { ok: true };
    });
  }

  /**
   * Quit-time protection (P0-04 + P1-02):
   * - Freezes new edits so revisions cannot race past flush
   * - Waits for any in-flight write queue
   * - Converges undo-while-in-flight (`A -> B -> A`) and ensures final revision is EITHER
   *   committed to server OR protected by OS-encrypted draft!
   */
  async flushForQuit(): Promise<{ ok: boolean; reason?: string }> {
    this.clearAllTimers();
    this.setState({ frozenForQuit: true });

    try {
      // Wait for any already-queued write to settle first.
      await this.writeChain.catch(() => {});

      if (!this.hasUnsavedChanges()) {
        return { ok: true };
      }

      if (this.state.pendingRecoveryDraft) {
        return {
          ok: false,
          reason: `${this.state.date} 存在尚未处理的恢复草稿与新输入，请先确认后再退出`,
        };
      }

      // First protect latest stable content in encrypted draft (unless currently in IME composition).
      if (!this.state.composing) {
        const draftOk = await this.persistEmergencyDraftNow();
        if (!draftOk) {
          return {
            ok: false,
            reason:
              this.state.draftError ?? `${this.state.date} 的日记草稿未能加密落盘，拒绝退出`,
          };
        }
      }

      // Attempt formal save convergence if not paused or composing.
      if (!this.isPausedForConflict() && !this.state.composing) {
        await this.flushSaveNow();
      }

      // Final verification: either completely clean OR latest revision is OS-encrypted on disk.
      if (!this.hasUnsavedChanges()) {
        return { ok: true };
      }
      if (this.state.protectedByOs && this.state.protectedRevision >= this.state.revision) {
        return { ok: true };
      }
      return {
        ok: false,
        reason: `${this.state.date} 的最新编辑尚未确认保存或加密保护`,
      };
    } finally {
      this.setState({ frozenForQuit: false });
    }
  }

  dispose(): void {
    this.clearAllTimers();
    this.listeners.clear();
  }

  private clearSaveMaxTimer(): void {
    if (this.saveMaxWaitTimer) {
      clearTimeout(this.saveMaxWaitTimer);
      this.saveMaxWaitTimer = null;
    }
  }

  private clearDraftMaxTimer(): void {
    if (this.draftMaxWaitTimer) {
      clearTimeout(this.draftMaxWaitTimer);
      this.draftMaxWaitTimer = null;
    }
  }

  private clearSaveTimers(): void {
    if (this.saveDebounceTimer) {
      clearTimeout(this.saveDebounceTimer);
      this.saveDebounceTimer = null;
    }
    this.clearSaveMaxTimer();
  }

  private clearAllTimers(): void {
    this.clearSaveTimers();
    if (this.draftDebounceTimer) {
      clearTimeout(this.draftDebounceTimer);
      this.draftDebounceTimer = null;
    }
    this.clearDraftMaxTimer();
  }
}

/**
 * Window-scoped registry guaranteeing one editing session per (instanceId, date)
 * regardless of which space opened the diary.
 */
export class DiarySessionRegistry {
  private readonly sessions = new Map<string, DiaryEditorSession>();

  private key(instanceId: string, date: string): string {
    return `${instanceId}::${date}`;
  }

  get(instanceId: string, date: string): DiaryEditorSession | undefined {
    return this.sessions.get(this.key(instanceId, date));
  }

  getOrCreate(
    snapshot: DiarySnapshotDto,
    transport: DiarySessionTransport,
    options?: {
      recoveredDraft?: DiaryDraftDto | null;
      draftLoadError?: string | null;
    },
  ): DiaryEditorSession {
    const k = this.key(snapshot.instanceId, snapshot.date);
    const existing = this.sessions.get(k);
    if (existing) {
      existing.reconcileRemoteSnapshot(snapshot);
      return existing;
    }
    const created = new DiaryEditorSession(snapshot, transport, options);
    this.sessions.set(k, created);
    return created;
  }

  async flushAllForQuit(): Promise<{ ok: boolean; reason?: string }> {
    for (const session of this.sessions.values()) {
      const res = await session.flushForQuit();
      if (!res.ok) return res;
    }
    return { ok: true };
  }

  /**
   * Before releasing sessions belonging to a previous database instance, protect any dirty text
   * into encrypted emergency drafts under their original instanceId (P1-04).
   */
  async prepareAndClearForInstanceChange(activeInstanceId: string | null): Promise<void> {
    const toRemove: Array<[string, DiaryEditorSession]> = [];
    for (const [k, session] of this.sessions.entries()) {
      if (!activeInstanceId || session.getState().instanceId !== activeInstanceId) {
        toRemove.push([k, session]);
      }
    }
    for (const [k, session] of toRemove) {
      if (session.hasUnsavedChanges()) {
        await session.persistEmergencyDraftNow().catch(() => false);
      }
      session.dispose();
      this.sessions.delete(k);
    }
  }

  clearForInstanceChange(activeInstanceId: string | null): void {
    for (const [k, session] of this.sessions.entries()) {
      if (!activeInstanceId || session.getState().instanceId !== activeInstanceId) {
        session.dispose();
        this.sessions.delete(k);
      }
    }
  }
}

export const windowDiarySessionRegistry = new DiarySessionRegistry();
