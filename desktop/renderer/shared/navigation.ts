import type { QueryClient } from '@tanstack/react-query';
import type { ComponentType } from 'react';
import type { DataChangeEventDto } from '@bridge/types';

export type SpaceId = 'home' | 'report' | 'mindspace' | 'records' | 'activity' | 'settings';

export type TargetId =
  | 'home.canvas'
  | 'report.view'
  | 'mindspace.entry'
  | 'diary.day'
  | 'mindspace.mood'
  | 'mindspace.values'
  | 'mindspace.commitments'
  | 'records.home'
  | 'activity.home'
  | 'settings.home';

export interface TargetParamsMap {
  'home.canvas': Record<string, never>;
  'report.view': { period?: 'daily' | 'weekly' | 'monthly'; date?: string };
  'mindspace.entry': Record<string, never>;
  'diary.day': { date?: string; initialMode?: 'read' | 'edit' };
  'mindspace.mood': Record<string, never>;
  'mindspace.values': Record<string, never>;
  'mindspace.commitments': Record<string, never>;
  'records.home': { typeId?: string };
  'activity.home': { initialPage?: 'overview' | 'timeline' };
  'settings.home': Record<string, never>;
}

export type NavTarget<T extends TargetId = TargetId> = {
  [K in T]: { targetId: K; params: TargetParamsMap[K] };
}[T];

export interface NavVisit {
  visitId: string;
  target: NavTarget;
  ownerSpace: SpaceId;
}

export interface PageNavContext {
  visitId: string;
  canGoBack: boolean;
  backLabel: string | null;
  pushTarget: (target: NavTarget) => void;
  replaceTarget: (target: NavTarget) => void;
  goBack: () => void;
  selectSpace: (spaceId: SpaceId) => void;
}

export interface PageComponentProps<T extends TargetId = TargetId> {
  params: TargetParamsMap[T];
  nav: PageNavContext;
}

export interface TargetDeclaration<T extends TargetId = TargetId> {
  targetId: T;
  ownerSpace: SpaceId;
  title: string;
  component: ComponentType<PageComponentProps<T>>;
}

export type AnyTargetDeclaration = {
  [K in TargetId]: TargetDeclaration<K>;
}[TargetId];

export interface DockEntryDeclaration {
  spaceId: SpaceId;
  label: string;
  shortDescription: string;
  defaultTarget: NavTarget;
  accentColor: string;
}

export interface ModuleLifecycleHooks {
  onDataChanged?: (event: DataChangeEventDto, queryClient: QueryClient) => void;
  onInstanceChanging?: (nextInstanceId: string | null) => Promise<void> | void;
  flushForQuit?: () => Promise<{ ok: boolean; reason?: string }>;
}

export interface ModuleDeclaration {
  moduleId: string;
  targets: readonly AnyTargetDeclaration[];
  lifecycle?: ModuleLifecycleHooks;
}

export function getTodayLocalDateKey(now: Date = new Date()): string {
  const year = now.getFullYear();
  const month = String(now.getMonth() + 1).padStart(2, '0');
  const day = String(now.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

export function isValidLocalDateKey(raw: string | undefined): raw is string {
  if (!raw || !/^\d{4}-\d{2}-\d{2}$/.test(raw)) return false;
  const parts = raw.split('-').map(Number);
  const y = parts[0] ?? 0;
  const m = parts[1] ?? 0;
  const d = parts[2] ?? 0;
  const probe = new Date(y, m - 1, d);
  return probe.getFullYear() === y && probe.getMonth() === m - 1 && probe.getDate() === d;
}
