import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazyMindSpaceEntry = lazy(() => import('./MindSpaceEntryPage'));

export const mindspaceSpace: ModuleDeclaration = {
  moduleId: 'space-mindspace',
  targets: [
    {
      targetId: 'mindspace.entry',
      ownerSpace: 'mindspace',
      title: '心灵空间',
      component: LazyMindSpaceEntry,
    },
  ],
};
