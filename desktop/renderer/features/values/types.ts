import type { CoreValueDto, ScenarioKind, ValueFilamentDto, ValueScenarioDto } from '@bridge/types';

export type { ScenarioKind };

export interface ValueScenario {
  id: string;
  valueId: string;
  kind: ScenarioKind;
  context: string;
  commitment: string;
  practice: string;
  quadrant: 0 | 1 | 2 | 3;
  sortOrder: number;
}

export interface CoreValue {
  id: string;
  roman: string;
  keyword: string;
  english: string;
  essence: string;
  accent: string;
  haloRgb: string;
  worldNorm: { x: number; y: number; z: number };
  mobileNorm: { x: number; y: number };
  sortOrder: number;
  scenarios: ValueScenario[];
}

export interface ValueFilament {
  id: string;
  from: string;
  to: string;
  tension: number;
}

export function mapScenarioDto(dto: ValueScenarioDto): ValueScenario {
  const q = Math.max(0, Math.min(3, Math.trunc(dto.quadrant))) as 0 | 1 | 2 | 3;
  return {
    id: dto.id,
    valueId: dto.value_id,
    kind: dto.kind,
    context: dto.context,
    commitment: dto.commitment,
    practice: dto.practice,
    quadrant: q,
    sortOrder: dto.sort_order,
  };
}

export function mapCoreValueDto(dto: CoreValueDto): CoreValue {
  return {
    id: dto.id,
    roman: dto.roman,
    keyword: dto.keyword,
    english: dto.english,
    essence: dto.essence,
    accent: dto.accent,
    haloRgb: dto.halo_rgb,
    worldNorm: { x: dto.world_x, y: dto.world_y, z: dto.world_z },
    mobileNorm: { x: dto.mobile_x, y: dto.mobile_y },
    sortOrder: dto.sort_order,
    scenarios: dto.scenarios.map(mapScenarioDto),
  };
}

export function mapFilamentDto(dto: ValueFilamentDto): ValueFilament {
  return {
    id: dto.id,
    from: dto.from_value_id,
    to: dto.to_value_id,
    tension: dto.tension,
  };
}
