import { buildWidgetRegistry } from '@renderer/shared/widgets';
import { commitmentsModule } from '@renderer/features/commitments/module';
import { habitsModule } from '@renderer/features/habits/module';
import { diaryModule } from '@renderer/features/diary/module';
import { mediaModule } from '@renderer/features/media/module';
import { moodModule } from '@renderer/features/mood/module';
import { recordsModule } from '@renderer/features/records/module';
import { valuesModule } from '@renderer/features/values/module';
import { homeSpace } from '@renderer/spaces/home/module';
import { mindspaceSpace } from '@renderer/spaces/mindspace/module';
import { activityModule } from '@renderer/features/activity/module';
import { reportSpace } from '@renderer/spaces/report/module';
import { settingsSpace } from '@renderer/spaces/settings/module';
import type {
  AnyTargetDeclaration,
  DockEntryDeclaration,
  ModuleDeclaration,
  SpaceId,
  TargetId,
} from '@renderer/shared/navigation';

export interface AppCatalog {
  widgets: ReturnType<typeof buildWidgetRegistry>;
  modules: readonly ModuleDeclaration[];
  dockEntries: readonly DockEntryDeclaration[];
  targetsById: ReadonlyMap<TargetId, AnyTargetDeclaration>;
  dockBySpaceId: ReadonlyMap<SpaceId, DockEntryDeclaration>;
}

export const DEFAULT_DOCK_ENTRIES: readonly DockEntryDeclaration[] = [
  {
    spaceId: 'home',
    label: '首页',
    shortDescription: '自定义小组件画布',
    defaultTarget: { targetId: 'home.canvas', params: {} },
    accentColor: '#2056A8',
  },
  {
    spaceId: 'activity',
    label: '时间',
    shortDescription: '时间线、时段记录与电脑活动',
    defaultTarget: { targetId: 'activity.home', params: {} },
    accentColor: '#4F46E5',
  },
  {
    spaceId: 'mindspace',
    label: '心灵空间',
    shortDescription: '心情、日记、价值与承诺',
    defaultTarget: { targetId: 'mindspace.entry', params: {} },
    accentColor: '#A63737',
  },
  {
    spaceId: 'records',
    label: '自定义记录',
    shortDescription: '多媒体手记与结构化记录',
    defaultTarget: { targetId: 'records.home', params: {} },
    accentColor: '#0E7490',
  },
  {
    spaceId: 'habits',
    label: '习惯',
    shortDescription: '今日打卡、习惯管理与链条',
    defaultTarget: { targetId: 'habits.home', params: {} },
    accentColor: '#107656',
  },
  {
    spaceId: 'report',
    label: '回顾',
    shortDescription: '日/周/月跨模块回顾',
    defaultTarget: { targetId: 'report.view', params: { period: 'daily' } },
    accentColor: '#7C462F',
  },
  {
    spaceId: 'settings',
    label: '设置',
    shortDescription: '本地服务、镜像与双端同步',
    defaultTarget: { targetId: 'settings.home', params: {} },
    accentColor: '#475569',
  },
];

export const REGISTERED_MODULES: readonly ModuleDeclaration[] = [
  homeSpace,
  habitsModule,
  reportSpace,
  mindspaceSpace,
  diaryModule,
  moodModule,
  valuesModule,
  commitmentsModule,
  mediaModule,
  recordsModule,
  activityModule,
  settingsSpace,
];

export function buildAndValidateCatalog(
  modules: readonly ModuleDeclaration[],
  dockEntries: readonly DockEntryDeclaration[],
): AppCatalog {
  const seenModules = new Set<string>();
  const targetsById = new Map<TargetId, AnyTargetDeclaration>();

  for (const mod of modules) {
    if (seenModules.has(mod.moduleId)) {
      throw new Error(`Duplicate moduleId detected in catalog: ${mod.moduleId}`);
    }
    seenModules.add(mod.moduleId);
    for (const target of mod.targets) {
      if (targetsById.has(target.targetId)) {
        throw new Error(
          `Duplicate targetId "${target.targetId}" declared by module "${mod.moduleId}"`,
        );
      }
      targetsById.set(target.targetId, target);
    }
  }

  const dockBySpaceId = new Map<SpaceId, DockEntryDeclaration>();
  for (const entry of dockEntries) {
    if (dockBySpaceId.has(entry.spaceId)) {
      throw new Error(`Duplicate Dock spaceId detected: ${entry.spaceId}`);
    }
    const defaultTargetDecl = targetsById.get(entry.defaultTarget.targetId);
    if (!defaultTargetDecl) {
      throw new Error(
        `Dock entry "${entry.spaceId}" points to unregistered target "${entry.defaultTarget.targetId}"`,
      );
    }
    if (defaultTargetDecl.ownerSpace !== entry.spaceId) {
      throw new Error(
        `Dock entry "${entry.spaceId}" defaultTarget "${entry.defaultTarget.targetId}" belongs to "${defaultTargetDecl.ownerSpace}"`,
      );
    }
    dockBySpaceId.set(entry.spaceId, entry);
  }

  for (const target of targetsById.values()) {
    if (!dockBySpaceId.has(target.ownerSpace)) {
      throw new Error(
        `Target "${target.targetId}" references unregistered ownerSpace "${target.ownerSpace}"`,
      );
    }
  }

  return {
    widgets: buildWidgetRegistry(modules.flatMap((mod) => mod.widgets ?? [])),
    modules,
    dockEntries,
    targetsById,
    dockBySpaceId,
  };
}

export const appCatalog: AppCatalog = buildAndValidateCatalog(
  REGISTERED_MODULES,
  DEFAULT_DOCK_ENTRIES,
);
