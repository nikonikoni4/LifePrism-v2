import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { ActivityPlaceholderPage, RecordsPlaceholderPage } from './PlaceholderPages';

export const placeholderSpaces: ModuleDeclaration = {
  moduleId: 'space-placeholders',
  targets: [
    {
      targetId: 'records.home',
      ownerSpace: 'records',
      title: '自定义记录',
      component: RecordsPlaceholderPage,
    },
    {
      targetId: 'activity.home',
      ownerSpace: 'activity',
      title: '电脑活动',
      component: ActivityPlaceholderPage,
    },
  ],
};
