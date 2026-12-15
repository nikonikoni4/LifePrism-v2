import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { ActivityPlaceholderPage } from './PlaceholderPages';

export const placeholderSpaces: ModuleDeclaration = {
  moduleId: 'space-placeholders',
  targets: [
    {
      targetId: 'activity.home',
      ownerSpace: 'activity',
      title: '电脑活动',
      component: ActivityPlaceholderPage,
    },
  ],
};
