import type { QueryClient } from '@tanstack/react-query';
import type { ComponentType } from 'react';
import type { DataChangeEventDto } from '@bridge/types';

export type SpaceId = 'home' | 'habits' | 'report' | 'mindspace' | 'records' | 'activity' | 'settings';

export type TargetId =
  | 'home.canvas'
  | 'habits.home'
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
  'habits.home': Record<string, never>;
  'report.view': {
    period?: 'daily' | 'weekly' | 'monthly';
    date?: string;
    from?: { period: 'weekly' | 'monthly'; date: string };
  };
  'mindspace.entry': Record<string, never>;
  'diary.day': { date?: string; initialMode?: 'read' | 'edit' };
  'mindspace.mood': { entryId?: string; day?: string };
  'mindspace.values': { valueId?: string };
  'mindspace.commitments': { commitmentId?: string };
  'records.home': { typeId?: string; entryId?: string };
  'activity.home': {
    initialPage?: 'overview' | 'timeline' | 'review';
    day?: string;
    review?: { id: string; day: string };
  };
  'settings.home': { classificationRun?: string; activitySettings?: boolean; tab?: 'sync' | 'providers' };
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
  /** Stable while this visit is on the navigation stack, including when the page is unmounted. */
  visitKey?: object;
  canGoBack: boolean;
  backLabel: string | null;
  pushTarget: (target: NavTarget) => void;
  replaceTarget: (target: NavTarget) => void;
  goBack: () => void;
  selectSpace: (spaceId: SpaceId) => void;
}

/** Transient UI state lives as long as a visit, independent of backend query cache eviction. */
export function createVisitState<T>() {
  const visits = new WeakMap<object, Map<string, T>>();
  return {
    get: (nav: PageNavContext, key: string) => visits.get(nav.visitKey ?? nav)?.get(key),
    set(nav: PageNavContext, key: string, value: T) {
      const visit = nav.visitKey ?? nav;
      const state = visits.get(visit) ?? new Map<string, T>();
      state.set(key, value);
      visits.set(visit, state);
    },
  };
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
  widgets?: readonly import('./widgets').WidgetDefinition[];
  targets: readonly AnyTargetDeclaration[];
  lifecycle?: ModuleLifecycleHooks;
}

export { getTodayLocalDateKey, isValidLocalDateKey } from './time';
