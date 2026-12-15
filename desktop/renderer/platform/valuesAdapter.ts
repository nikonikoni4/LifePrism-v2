import type {
  CoreValueDto,
  CreateCoreValueInputDto,
  CreateFilamentInputDto,
  CreateScenarioInputDto,
  UpdateCoreValueInputDto,
  UpdateScenarioInputDto,
  ValueFilamentDto,
  ValueScenarioDto,
  ValueUniverseDto,
} from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const valuesAdapter = {
  getUniverse(): Promise<ValueUniverseDto> {
    return getDesktopBridge().values.getUniverse();
  },
  createValue(input: CreateCoreValueInputDto): Promise<CoreValueDto> {
    return getDesktopBridge().values.createValue(input);
  },
  updateValue(input: UpdateCoreValueInputDto): Promise<CoreValueDto> {
    return getDesktopBridge().values.updateValue(input);
  },
  deleteValue(
    valueId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ deleted: boolean }> {
    return getDesktopBridge().values.deleteValue(valueId, connectionGen, expectedInstanceId);
  },
  createScenario(input: CreateScenarioInputDto): Promise<ValueScenarioDto> {
    return getDesktopBridge().values.createScenario(input);
  },
  updateScenario(input: UpdateScenarioInputDto): Promise<ValueScenarioDto> {
    return getDesktopBridge().values.updateScenario(input);
  },
  deleteScenario(
    scenarioId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ deleted: boolean }> {
    return getDesktopBridge().values.deleteScenario(scenarioId, connectionGen, expectedInstanceId);
  },
  createFilament(input: CreateFilamentInputDto): Promise<ValueFilamentDto> {
    return getDesktopBridge().values.createFilament(input);
  },
  deleteFilament(
    filamentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ deleted: boolean }> {
    return getDesktopBridge().values.deleteFilament(filamentId, connectionGen, expectedInstanceId);
  },
};
