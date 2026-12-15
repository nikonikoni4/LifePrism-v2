import type {
  DiaryConflictCopyDto,
  DiaryConflictIntentDto,
  DiaryConflictIntentSaveAckDto,
  DiaryDeleteOutcomeDto,
  DiaryDeleteRequestDto,
  DiaryDraftClearInputDto,
  DiaryDraftDto,
  DiaryDraftLoadResultDto,
  DiaryDraftSaveAckDto,
  DiaryDraftSaveInputDto,
  DiaryEntryDto,
  DiarySaveOutcomeDto,
  DiarySaveRequestDto,
  DiarySnapshotDto,
  MirrorReconcileResultDto,
} from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const diaryAdapter = {
  list(params?: {
    startDate?: string;
    endDate?: string;
    keyword?: string;
  }): Promise<DiaryEntryDto[]> {
    return getDesktopBridge().diary.list(params);
  },
  getSnapshot(date: string): Promise<DiarySnapshotDto> {
    return getDesktopBridge().diary.getSnapshot(date);
  },
  save(input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto> {
    return getDesktopBridge().diary.save(input);
  },
  delete(input: DiaryDeleteRequestDto): Promise<DiaryDeleteOutcomeDto> {
    return getDesktopBridge().diary.delete(input);
  },
  listConflicts(params?: {
    diaryDate?: string;
    unresolvedOnly?: boolean;
  }): Promise<DiaryConflictCopyDto[]> {
    return getDesktopBridge().diary.listConflicts(params);
  },
  resolveConflict(
    conflictId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<DiaryConflictCopyDto> {
    return getDesktopBridge().diary.resolveConflict(conflictId, connectionGen, expectedInstanceId);
  },
  reconcileMirror(params?: {
    date?: string;
    force?: boolean;
    connectionGen?: number;
    expectedInstanceId?: string;
  }): Promise<MirrorReconcileResultDto> {
    return getDesktopBridge().diary.reconcileMirror(params);
  },
  saveDraft(input: DiaryDraftSaveInputDto): Promise<DiaryDraftSaveAckDto> {
    return getDesktopBridge().diary.saveDraft(input);
  },
  loadDraft(params: { instanceId: string; date: string }): Promise<DiaryDraftLoadResultDto> {
    return getDesktopBridge().diary.loadDraft(params);
  },
  clearDraft(params: DiaryDraftClearInputDto): Promise<{ cleared: boolean }> {
    return getDesktopBridge().diary.clearDraft(params);
  },
  listDrafts(instanceId: string): Promise<DiaryDraftDto[]> {
    return getDesktopBridge().diary.listDrafts(instanceId);
  },
  saveConflictIntent(
    intent: Omit<DiaryConflictIntentDto, 'updatedAt'>,
  ): Promise<DiaryConflictIntentSaveAckDto> {
    return getDesktopBridge().diary.saveConflictIntent(intent);
  },
  loadConflictIntent(params: {
    instanceId: string;
    date: string;
    conflictId: string;
  }): Promise<DiaryConflictIntentDto | null> {
    return getDesktopBridge().diary.loadConflictIntent(params);
  },
  listConflictIntents(params: {
    instanceId: string;
    date: string;
  }): Promise<DiaryConflictIntentDto[]> {
    return getDesktopBridge().diary.listConflictIntents(params);
  },
  clearConflictIntent(params: {
    instanceId: string;
    date: string;
    conflictId: string;
  }): Promise<{ cleared: boolean }> {
    return getDesktopBridge().diary.clearConflictIntent(params);
  },
};
