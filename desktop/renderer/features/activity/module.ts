import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { lazy } from 'react';
const ActivityPage = lazy(() => import('./ActivityPage').then((mod) => ({ default: mod.ActivityPage })));
export const activityModule: ModuleDeclaration = {
  moduleId: 'activity',
  targets: [
    { targetId: 'activity.home', ownerSpace: 'activity', title: '电脑活动', component: ActivityPage },
  ],
};
