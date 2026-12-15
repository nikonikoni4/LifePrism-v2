import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { invalidateMoodQueries } from './api';

const LazyMoodPage = lazy(() => import('./MoodPage'));

export const moodModule: ModuleDeclaration = {
  moduleId: 'mood',
  targets: [
    {
      targetId: 'mindspace.mood',
      ownerSpace: 'mindspace',
      title: '心情',
      component: LazyMoodPage,
    },
  ],
  lifecycle: {
    onDataChanged: (event, queryClient) => {
      if (event.scope === 'mood') {
        invalidateMoodQueries(queryClient, event.instanceId);
      }
    },
  },
};
