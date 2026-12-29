import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

export const habitsModule: ModuleDeclaration = {
  moduleId: 'habits',
  targets: [
    {
      targetId: 'habits.home',
      ownerSpace: 'habits',
      title: '习惯',
      component: lazy(() => import('./HabitsPage')),
    },
  ],
  lifecycle: {
    onDataChanged(event, queryClient) {
      if (event.scope === 'habits') void queryClient.invalidateQueries({ queryKey: ['habits'] });
    },
  },
};
