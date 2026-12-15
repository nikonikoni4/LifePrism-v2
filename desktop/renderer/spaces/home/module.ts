import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazyHomePage = lazy(() => import('./HomePage'));

export const homeSpace: ModuleDeclaration = {
  moduleId: 'space-home',
  targets: [
    {
      targetId: 'home.canvas',
      ownerSpace: 'home',
      title: '首页',
      component: LazyHomePage,
    },
  ],
};
