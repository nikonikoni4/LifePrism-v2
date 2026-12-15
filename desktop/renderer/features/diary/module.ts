import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { invalidateDiaryQueries } from './api';
import { windowDiarySessionRegistry } from './editorSession';

const LazyDiaryPage = lazy(() => import('./DiaryPage'));

export const diaryModule: ModuleDeclaration = {
  moduleId: 'diary',
  targets: [
    {
      targetId: 'diary.day',
      ownerSpace: 'mindspace',
      title: '日记',
      component: LazyDiaryPage,
    },
  ],
  lifecycle: {
    onDataChanged: (event, queryClient) => {
      if (event.scope === 'diary' || event.scope === 'conflicts' || event.scope === 'mirror') {
        invalidateDiaryQueries(queryClient, event.instanceId, event.dates);
      }
    },
    onInstanceChanging: (nextInstanceId) =>
      windowDiarySessionRegistry.prepareAndClearForInstanceChange(nextInstanceId),
    flushForQuit: () => windowDiarySessionRegistry.flushAllForQuit(),
  },
};
