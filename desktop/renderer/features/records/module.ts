import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

export const recordsModule: ModuleDeclaration = {
  moduleId: 'records',
  targets: [
    {
      targetId: 'records.home',
      ownerSpace: 'records',
      title: '自定义记录',
      component: lazy(() => import('./RecordsPage')),
    },
  ],
  lifecycle: {
    onDataChanged(event, client) {
      if (event.scope === 'records') {
        void client.invalidateQueries({ queryKey: ['records', event.instanceId] });
      }
    },
  },
};
