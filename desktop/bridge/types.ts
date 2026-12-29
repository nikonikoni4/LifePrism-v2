import type { components } from './generated/local-api';

type ApiSchemas = components['schemas'];

export type RecordTypeDto = ApiSchemas['CustomTypeDTO'];
export type RecordEntryDto = ApiSchemas['CustomRecordDTO'];
export type RecordFieldDto = ApiSchemas['CustomFieldDTO'];
export type RecordsData = {
  types: RecordTypeDto[];
  deletedTypes?: RecordTypeDto[];
  entries: RecordEntryDto[];
  hasEarlier?: boolean;
};
export type RecordLoadOptions = { startTime?: string; endTime?: string; entryId?: string };
export type RecordCommand =
  | { action: 'type'; data: ApiSchemas['CustomTypeData'] }
  | { action: 'entry'; data: ApiSchemas['CustomRecordData']; remove: string[]; media_order: string[]; transcripts: Record<string,string> }
  | { action: 'delete'; collection: 'types' | 'entries' };
export type RecordChange = RecordCommand & {
  id: string;
  connectionGen: number;
  expectedInstanceId: string;
  syncSeq: number;
};

export type ResourceState = ApiSchemas['DiaryDeleteResponse']['resource_state'];

export type MirrorStatus = ApiSchemas['DiarySaveResponse']['mirror_status'];

export type MediaKind = ApiSchemas['MediaAttachmentResponse']['media_kind'];

export type MediaOwnerType = 'diary' | 'mood_entry' | 'custom_record';

export type BackendHealthDto = ApiSchemas['HealthResponse'];
export type DiaryEntryDto = ApiSchemas['DiaryResponse'];
export type DiarySaveResponseDto = ApiSchemas['DiarySaveResponse'];
export type DiaryDeleteResponseDto = ApiSchemas['DiaryDeleteResponse'];
export type DiaryConflictCopyDto = ApiSchemas['DiaryConflictResponse'];
export type MirrorReconcileResultDto = ApiSchemas['MirrorReconcileResponse'];
export type MediaAttachmentDto = ApiSchemas['MediaAttachmentResponse'];
export type MediaDeleteResponseDto = ApiSchemas['MediaDeleteResponse'];
export type DiarySaveHttpRequest = ApiSchemas['DiarySaveRequest'];
export type MirrorReconcileHttpRequest = ApiSchemas['MirrorReconcileRequest'];

export type MoodEntryDto = ApiSchemas['MoodEntryResponse'];
export type MoodWordDto = ApiSchemas['MoodWordResponse'];
export type MoodFactorDto = ApiSchemas['MoodFactorResponse'];
export type MoodDeleteResponseDto = ApiSchemas['MoodDeleteResponse'];
export type MoodEntryCreateHttpRequest = ApiSchemas['MoodEntryCreateRequest'];
export type MoodEntryUpdateHttpRequest = ApiSchemas['MoodEntryUpdateRequest'];
export type MoodWordCreateHttpRequest = ApiSchemas['MoodWordCreateRequest'];
export type MoodWordUpdateHttpRequest = ApiSchemas['MoodWordUpdateRequest'];
export type MoodFactorCreateHttpRequest = ApiSchemas['MoodFactorCreateRequest'];
export type MoodFactorUpdateHttpRequest = ApiSchemas['MoodFactorUpdateRequest'];
export type MoodLexiconReorderHttpRequest = ApiSchemas['MoodLexiconReorderRequest'];

export interface BackendStatusDto {
  state: 'starting' | 'ready' | 'restarting' | 'error' | 'stopped';
  connectionGen: number;
  instanceId: string | null;
  mirrorEnabled: boolean;
  syncEnabled: boolean;
  errorCode: string | null;
  errorDetail: string | null;
}

export interface OccConflictDto {
  resource_type: string;
  resource_id: string;
  instance_id: string;
  expected_state: ResourceState;
  expected_sync_seq: number;
  expected_instance_id: string;
  current_state: ResourceState;
  current_sync_seq: number;
  deleted_at: string | null;
  latest: DiaryEntryDto | null;
}

export type DiarySnapshotDto =
  | {
      state: 'active';
      date: string;
      instanceId: string;
      syncSeq: number;
      entry: DiaryEntryDto;
    }
  | {
      state: 'absent' | 'deleted';
      date: string;
      instanceId: string;
      syncSeq: number;
      deletedAt: string | null;
      entry: null;
    };

export interface DiarySaveRequestDto {
  date: string;
  contentMd: string;
  expectedState: ResourceState;
  expectedSyncSeq: number;
  expectedInstanceId: string;
  connectionGen: number;
}

export type DiarySaveOutcomeDto =
  | { ok: true; entry: DiarySaveResponseDto }
  | { ok: false; kind: 'conflict'; code: string; detail: string; conflict: OccConflictDto }
  | { ok: false; kind: 'instance_mismatch'; code: string; detail: string }
  | { ok: false; kind: 'validation' | 'unavailable' | 'unknown'; code: string; detail: string };

export interface DiaryDeleteRequestDto {
  date: string;
  expectedState: ResourceState;
  expectedSyncSeq: number;
  expectedInstanceId: string;
  connectionGen: number;
}

export type DiaryDeleteOutcomeDto =
  | { ok: true; result: DiaryDeleteResponseDto }
  | { ok: false; kind: 'conflict'; code: string; detail: string; conflict: OccConflictDto }
  | { ok: false; kind: 'instance_mismatch'; code: string; detail: string }
  | { ok: false; kind: 'validation' | 'unavailable' | 'unknown'; code: string; detail: string };

export interface DiaryDraftDto {
  instanceId: string;
  date: string;
  sessionId: string;
  revision: number;
  contentMd: string;
  baseState: ResourceState;
  baseSyncSeq: number;
  updatedAt: string;
  protectedByOs: boolean;
}

export interface DiaryDraftSaveInputDto {
  instanceId: string;
  date: string;
  sessionId: string;
  revision: number;
  contentMd: string;
  baseState: ResourceState;
  baseSyncSeq: number;
  supersedeSessionId?: string;
  forceOverwrite?: boolean;
}

export type DiaryDraftSaveErrorReason =
  | 'encryption_unavailable'
  | 'existing_unreadable'
  | 'recovery_draft_protected'
  | 'io_error';

export interface DiaryDraftSaveAckDto {
  saved: boolean;
  revision: number;
  protectedByOs: boolean;
  reason?: DiaryDraftSaveErrorReason;
  error: string | null;
}

export type DiaryDraftLoadResultDto =
  | { status: 'ok'; draft: DiaryDraftDto; error: null }
  | { status: 'not_found'; draft: null; error: null }
  | { status: 'corrupted' | 'decryption_failed' | 'io_error'; draft: null; error: string };

export interface DiaryDraftClearInputDto {
  instanceId: string;
  date: string;
  sessionId?: string;
  maxRevision?: number;
  force?: boolean;
}

export type ConflictResolutionAction = 'keep_current' | 'overwrite' | 'append';

export interface DiaryConflictIntentDto {
  instanceId: string;
  date: string;
  conflictId: string;
  conflictContentHash: string;
  action: ConflictResolutionAction;
  baseState: ResourceState;
  baseSyncSeq: number;
  targetContentMd: string;
  targetContentHash: string;
  stage: 'planned' | 'main_confirmed';
  confirmedSyncSeq: number | null;
  updatedAt: string;
}

export interface DiaryConflictIntentSaveAckDto {
  saved: boolean;
  protectedByOs: boolean;
  reason?: 'encryption_unavailable' | 'io_error';
  error: string | null;
}

export type MediaPickUploadOutcomeDto =
  | { ok: true; cancelled: true; items: [] }
  | { ok: true; cancelled: false; items: MediaAttachmentDto[]; failures: Array<{ fileName: string; reason: string }> }
  | { ok: false; code: string; detail: string };

export interface MediaUploadBytesItemDto {
  fileName: string;
  mimeType?: string;
  bytes: Uint8Array;
}

export type MediaBatchUploadOutcomeDto =
  | {
      ok: true;
      empty: true;
      items: [];
      failures: [];
    }
  | {
      ok: true;
      empty: false;
      items: MediaAttachmentDto[];
      failures: Array<{ fileName: string; reason: string }>;
    }
  | { ok: false; code: string; detail: string };

export interface MoodListEntriesParamsDto {
  startTime?: string;
  endTime?: string;
  keyword?: string;
  moodWord?: string;
  factor?: string;
}

export interface MoodCreateEntryInputDto {
  id?: string;
  score: number;
  moodWords?: string[];
  factors?: string[];
  content?: string;
  occurredAt?: string;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface MoodUpdateEntryInputDto {
  entryId: string;
  score?: number;
  moodWords?: string[];
  factors?: string[];
  content?: string;
  occurredAt?: string;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface MoodCreateWordInputDto {
  name: string;
  icon?: string;
  color?: string;
  suggestedScore?: number;
  sortOrder?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface MoodUpdateWordInputDto {
  wordId: string;
  name?: string;
  icon?: string;
  color?: string;
  suggestedScore?: number;
  sortOrder?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface MoodCreateFactorInputDto {
  name: string;
  sortOrder?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface MoodUpdateFactorInputDto {
  factorId: string;
  name?: string;
  sortOrder?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface DataChangeEventDto {
  connectionGen: number;
  instanceId: string;
  scope:
    | 'diary'
    | 'media'
    | 'conflicts'
    | 'mirror'
    | 'mood'
    | 'values'
    | 'commitments'
    | 'records'
    | 'habits'
    | 'time_blocks';
  dates?: string[];
  ownerType?: string;
  ownerId?: string;
}

export interface QuitFlushRequestDto {
  requestId: string;
}

export type ScenarioKind = 'situation' | 'role';
export type CommitmentStatus = 'active' | 'completed' | 'archived';

export interface ValueScenarioDto {
  id: string;
  value_id: string;
  kind: ScenarioKind;
  context: string;
  commitment: string;
  practice: string;
  quadrant: number;
  sort_order: number;
  created_at: string;
  updated_at: string;
}

export interface CoreValueDto {
  id: string;
  roman: string;
  keyword: string;
  english: string;
  essence: string;
  accent: string;
  halo_rgb: string;
  world_x: number;
  world_y: number;
  world_z: number;
  mobile_x: number;
  mobile_y: number;
  sort_order: number;
  created_at: string;
  updated_at: string;
  scenarios: ValueScenarioDto[];
}

export interface ValueFilamentDto {
  id: string;
  from_value_id: string;
  to_value_id: string;
  tension: number;
}

export interface ValueUniverseDto {
  values: CoreValueDto[];
  filaments: ValueFilamentDto[];
}

export interface CreateCoreValueInputDto {
  keyword: string;
  english?: string;
  essence?: string;
  roman?: string;
  accent?: string;
  halo_rgb?: string;
  world_x?: number;
  world_y?: number;
  world_z?: number;
  mobile_x?: number;
  mobile_y?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface UpdateCoreValueInputDto {
  valueId: string;
  keyword?: string;
  english?: string;
  essence?: string;
  roman?: string;
  accent?: string;
  halo_rgb?: string;
  world_x?: number;
  world_y?: number;
  world_z?: number;
  mobile_x?: number;
  mobile_y?: number;
  sort_order?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface CreateScenarioInputDto {
  valueId: string;
  kind: ScenarioKind;
  context: string;
  commitment: string;
  practice?: string;
  quadrant?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface UpdateScenarioInputDto {
  scenarioId: string;
  kind?: ScenarioKind;
  context?: string;
  commitment?: string;
  practice?: string;
  quadrant?: number;
  sort_order?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface CreateFilamentInputDto {
  from_value_id: string;
  to_value_id: string;
  tension?: number;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface CommitmentDto {
  id: string;
  content: string;
  value_label: string;
  status: CommitmentStatus;
  status_note: string;
  created_at: string;
  updated_at: string;
}

export interface CommitmentListDto {
  items: CommitmentDto[];
  total: number;
}

export interface CreateCommitmentInputDto {
  content: string;
  value_label?: string;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface UpdateCommitmentInputDto {
  commitmentId: string;
  content?: string;
  value_label?: string;
  status?: CommitmentStatus;
  status_note?: string;
  connectionGen: number;
  expectedInstanceId?: string;
}

export interface DesktopBridgeApi {
  home(command: import('./home').HomeCommand): Promise<import('./home').HomeLayout | null>;
  activity: import('./activity').ActivityRequest;
  habits: import('./habits').HabitsRequest;
  timeBlocks: import('./timeBlocks').TimeBlocksRequest;
  settings: import('./settings').SettingsRequest;
  chat: import('./chat').ChatBridge;
  backend: {
    getStatus(): Promise<BackendStatusDto>;
    getHealth(): Promise<BackendHealthDto>;
    restart(): Promise<BackendStatusDto>;
    onStatusChanged(listener: (status: BackendStatusDto) => void): () => void;
    onDataChanged(listener: (event: DataChangeEventDto) => void): () => void;
  };
  diary: {
    list(params?: {
      startDate?: string;
      endDate?: string;
      keyword?: string;
    }): Promise<DiaryEntryDto[]>;
    getSnapshot(date: string): Promise<DiarySnapshotDto>;
    save(input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto>;
    delete(input: DiaryDeleteRequestDto): Promise<DiaryDeleteOutcomeDto>;
    listConflicts(params?: {
      diaryDate?: string;
      unresolvedOnly?: boolean;
    }): Promise<DiaryConflictCopyDto[]>;
    resolveConflict(
      conflictId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<DiaryConflictCopyDto>;
    reconcileMirror(params?: {
      date?: string;
      force?: boolean;
      connectionGen?: number;
      expectedInstanceId?: string;
    }): Promise<MirrorReconcileResultDto>;
    saveDraft(input: DiaryDraftSaveInputDto): Promise<DiaryDraftSaveAckDto>;
    loadDraft(params: { instanceId: string; date: string }): Promise<DiaryDraftLoadResultDto>;
    clearDraft(params: DiaryDraftClearInputDto): Promise<{ cleared: boolean }>;
    listDrafts(instanceId: string): Promise<DiaryDraftDto[]>;
    saveConflictIntent(
      intent: Omit<DiaryConflictIntentDto, 'updatedAt'>,
    ): Promise<DiaryConflictIntentSaveAckDto>;
    loadConflictIntent(params: {
      instanceId: string;
      date: string;
      conflictId: string;
    }): Promise<DiaryConflictIntentDto | null>;
    listConflictIntents(params: {
      instanceId: string;
      date: string;
    }): Promise<DiaryConflictIntentDto[]>;
    clearConflictIntent(params: {
      instanceId: string;
      date: string;
      conflictId: string;
    }): Promise<{ cleared: boolean }>;
  };
  media: {
    list(params: {
      ownerType: MediaOwnerType;
      ownerId?: string;
      ownerIds?: string[];
      includeDeleted?: boolean;
    }): Promise<MediaAttachmentDto[]>;
    pickAndUpload(params: {
      ownerType: MediaOwnerType;
      ownerId: string;
      connectionGen: number;
      expectedInstanceId?: string;
      startSortOrder?: number;
    }): Promise<MediaPickUploadOutcomeDto>;
    uploadFromClipboard(params: {
      ownerType: MediaOwnerType;
      ownerId: string;
      connectionGen: number;
      expectedInstanceId?: string;
      startSortOrder?: number;
    }): Promise<MediaBatchUploadOutcomeDto>;
    uploadBytes(params: {
      ownerType: MediaOwnerType;
      ownerId: string;
      connectionGen: number;
      expectedInstanceId?: string;
      startSortOrder?: number;
      items: MediaUploadBytesItemDto[];
    }): Promise<MediaBatchUploadOutcomeDto>;
    delete(
      attachmentId: string,
      connectionGen: number,
      expectedInstanceId?: string,
      stagedOnly?: boolean,
    ): Promise<MediaDeleteResponseDto>;
    updateSortOrder(
      attachmentId: string,
      sortOrder: number,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MediaAttachmentDto>;
    updateTranscript(
      attachmentId: string,
      transcriptText: string | null,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MediaAttachmentDto>;
  };
  mood: {
    listEntries(params?: MoodListEntriesParamsDto): Promise<MoodEntryDto[]>;
    createEntry(input: MoodCreateEntryInputDto): Promise<MoodEntryDto>;
    updateEntry(input: MoodUpdateEntryInputDto): Promise<MoodEntryDto>;
    deleteEntry(
      entryId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MoodDeleteResponseDto>;
    listWords(): Promise<MoodWordDto[]>;
    createWord(input: MoodCreateWordInputDto): Promise<MoodWordDto>;
    updateWord(input: MoodUpdateWordInputDto): Promise<MoodWordDto>;
    reorderWords(
      orderedIds: string[],
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MoodWordDto[]>;
    deleteWord(
      wordId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MoodDeleteResponseDto>;
    listFactors(): Promise<MoodFactorDto[]>;
    createFactor(input: MoodCreateFactorInputDto): Promise<MoodFactorDto>;
    updateFactor(input: MoodUpdateFactorInputDto): Promise<MoodFactorDto>;
    reorderFactors(
      orderedIds: string[],
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MoodFactorDto[]>;
    deleteFactor(
      factorId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<MoodDeleteResponseDto>;
  };
  values: {
    getUniverse(): Promise<ValueUniverseDto>;
    createValue(input: CreateCoreValueInputDto): Promise<CoreValueDto>;
    updateValue(input: UpdateCoreValueInputDto): Promise<CoreValueDto>;
    deleteValue(
      valueId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<{ deleted: boolean }>;
    createScenario(input: CreateScenarioInputDto): Promise<ValueScenarioDto>;
    updateScenario(input: UpdateScenarioInputDto): Promise<ValueScenarioDto>;
    deleteScenario(
      scenarioId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<{ deleted: boolean }>;
    createFilament(input: CreateFilamentInputDto): Promise<ValueFilamentDto>;
    deleteFilament(
      filamentId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<{ deleted: boolean }>;
  };
  records: {
    load(options?: RecordLoadOptions): Promise<RecordsData>;
    change(input: RecordChange): Promise<void>;
  };
  commitments: {
    list(status?: CommitmentStatus): Promise<CommitmentListDto>;
    create(input: CreateCommitmentInputDto): Promise<CommitmentDto>;
    update(input: UpdateCommitmentInputDto): Promise<CommitmentDto>;
    delete(
      commitmentId: string,
      connectionGen: number,
      expectedInstanceId?: string,
    ): Promise<{ deleted: boolean }>;
  };
  shell: {
    openExternalSafe(url: string): Promise<{ opened: boolean; reason?: string }>;
  };
  window: {
    onFlushBeforeQuit(listener: (req: QuitFlushRequestDto) => void): () => void;
    confirmQuitReady(requestId: string, ok: boolean, reason?: string): Promise<void>;
    onFocusRevalidate(listener: () => void): () => void;
  };
}
