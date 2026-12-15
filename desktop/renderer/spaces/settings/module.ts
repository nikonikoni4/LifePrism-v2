import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazySettingsPage = lazy(() => import('./SettingsPage'));

export const settingsSpace: ModuleDeclaration = {
  moduleId: 'space-settings',
  targets: [
    {
      targetId: 'settings.home',
      ownerSpace: 'settings',
      title: '设置',
      component: LazySettingsPage,
    },
  ],
};
