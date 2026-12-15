import type {
  CreateCoreValueInputDto,
  CreateFilamentInputDto,
  CreateScenarioInputDto,
  UpdateCoreValueInputDto,
  UpdateScenarioInputDto,
} from '@bridge/types';
import { valuesAdapter } from '@renderer/platform/valuesAdapter';
import {
  mapCoreValueDto,
  mapFilamentDto,
  mapScenarioDto,
  type CoreValue,
  type ValueFilament,
  type ValueScenario,
} from './types';

export interface MappedValueUniverse {
  values: CoreValue[];
  filaments: ValueFilament[];
}

export const valuesApi = {
  async getUniverse(): Promise<MappedValueUniverse> {
    const raw = await valuesAdapter.getUniverse();
    return {
      values: raw.values.map(mapCoreValueDto),
      filaments: raw.filaments.map(mapFilamentDto),
    };
  },
  async createValue(input: CreateCoreValueInputDto): Promise<CoreValue> {
    return mapCoreValueDto(await valuesAdapter.createValue(input));
  },
  async updateValue(input: UpdateCoreValueInputDto): Promise<CoreValue> {
    return mapCoreValueDto(await valuesAdapter.updateValue(input));
  },
  deleteValue(valueId: string, connectionGen: number, expectedInstanceId?: string) {
    return valuesAdapter.deleteValue(valueId, connectionGen, expectedInstanceId);
  },
  async createScenario(input: CreateScenarioInputDto): Promise<ValueScenario> {
    return mapScenarioDto(await valuesAdapter.createScenario(input));
  },
  async updateScenario(input: UpdateScenarioInputDto): Promise<ValueScenario> {
    return mapScenarioDto(await valuesAdapter.updateScenario(input));
  },
  deleteScenario(scenarioId: string, connectionGen: number, expectedInstanceId?: string) {
    return valuesAdapter.deleteScenario(scenarioId, connectionGen, expectedInstanceId);
  },
  async createFilament(input: CreateFilamentInputDto): Promise<ValueFilament> {
    return mapFilamentDto(await valuesAdapter.createFilament(input));
  },
  deleteFilament(filamentId: string, connectionGen: number, expectedInstanceId?: string) {
    return valuesAdapter.deleteFilament(filamentId, connectionGen, expectedInstanceId);
  },
};
