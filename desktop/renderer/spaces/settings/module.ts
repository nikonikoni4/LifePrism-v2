import { lazy } from 'react';
import { RefreshCw } from 'lucide-react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { extension } from '@renderer/shared/widgets';
import { SyncHomeCard } from './SyncHomeCard';
import './widgets.css';

const LazySettingsPage = lazy(() => import('./SettingsPage'));

export const settingsSpace: ModuleDeclaration = {
  moduleId: 'space-settings',
  widgets: [
    {
      ...extension('settings.sync'),
      title: '设备同步',
      icon: RefreshCw,
      detail: '立即同步手机数据与测试局域网连接',
      sizes: ['s', 'm'],
      views: { home: { size: 's', order: 50 } },
      component: SyncHomeCard,
    },
  ],
  targets: [
    {
      targetId: 'settings.home',
      ownerSpace: 'settings',
      title: '设置',
      component: LazySettingsPage,
    },
  ],
};
