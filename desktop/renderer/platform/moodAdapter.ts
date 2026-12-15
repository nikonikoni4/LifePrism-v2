import type {
  MoodCreateEntryInputDto,
  MoodCreateFactorInputDto,
  MoodCreateWordInputDto,
  MoodDeleteResponseDto,
  MoodEntryDto,
  MoodFactorDto,
  MoodListEntriesParamsDto,
  MoodUpdateEntryInputDto,
  MoodUpdateFactorInputDto,
  MoodUpdateWordInputDto,
  MoodWordDto,
} from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const moodAdapter = {
  listEntries(params?: MoodListEntriesParamsDto): Promise<MoodEntryDto[]> {
    return getDesktopBridge().mood.listEntries(params);
  },
  createEntry(input: MoodCreateEntryInputDto): Promise<MoodEntryDto> {
    return getDesktopBridge().mood.createEntry(input);
  },
  updateEntry(input: MoodUpdateEntryInputDto): Promise<MoodEntryDto> {
    return getDesktopBridge().mood.updateEntry(input);
  },
  deleteEntry(
    entryId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MoodDeleteResponseDto> {
    return getDesktopBridge().mood.deleteEntry(entryId, connectionGen, expectedInstanceId);
  },
  listWords(): Promise<MoodWordDto[]> {
    return getDesktopBridge().mood.listWords();
  },
  createWord(input: MoodCreateWordInputDto): Promise<MoodWordDto> {
    return getDesktopBridge().mood.createWord(input);
  },
  updateWord(input: MoodUpdateWordInputDto): Promise<MoodWordDto> {
    return getDesktopBridge().mood.updateWord(input);
  },
  reorderWords(
    orderedIds: string[],
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MoodWordDto[]> {
    return getDesktopBridge().mood.reorderWords(orderedIds, connectionGen, expectedInstanceId);
  },
  deleteWord(
    wordId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MoodDeleteResponseDto> {
    return getDesktopBridge().mood.deleteWord(wordId, connectionGen, expectedInstanceId);
  },
  listFactors(): Promise<MoodFactorDto[]> {
    return getDesktopBridge().mood.listFactors();
  },
  createFactor(input: MoodCreateFactorInputDto): Promise<MoodFactorDto> {
    return getDesktopBridge().mood.createFactor(input);
  },
  updateFactor(input: MoodUpdateFactorInputDto): Promise<MoodFactorDto> {
    return getDesktopBridge().mood.updateFactor(input);
  },
  reorderFactors(
    orderedIds: string[],
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MoodFactorDto[]> {
    return getDesktopBridge().mood.reorderFactors(orderedIds, connectionGen, expectedInstanceId);
  },
  deleteFactor(
    factorId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<MoodDeleteResponseDto> {
    return getDesktopBridge().mood.deleteFactor(factorId, connectionGen, expectedInstanceId);
  },
};
