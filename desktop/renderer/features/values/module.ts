import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazyValuesPage = lazy(() => import('./ValuesPage'));

export const valuesModule: ModuleDeclaration = {
  moduleId: 'values',
  targets: [
    {
      targetId: 'mindspace.values',
      ownerSpace: 'mindspace',
      title: '价值',
      component: LazyValuesPage,
    },
  ],
};
