import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazyCommitmentsPage = lazy(() => import('./CommitmentsPage'));

export const commitmentsModule: ModuleDeclaration = {
  moduleId: 'commitments',
  lifecycle: {
    onDataChanged(event, client) {
      if (event.scope === 'commitments') {
        void client.invalidateQueries({ queryKey: ['commitments', event.instanceId] });
      }
    },
  },
  targets: [
    {
      targetId: 'mindspace.commitments',
      ownerSpace: 'mindspace',
      title: '承诺',
      component: LazyCommitmentsPage,
    },
  ],
};
