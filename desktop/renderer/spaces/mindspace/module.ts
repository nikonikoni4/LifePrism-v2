import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import {
  CommitmentsPlaceholderPage,
  ValuesPlaceholderPage,
} from './ComingSoonSubPage';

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
    {
      targetId: 'mindspace.values',
      ownerSpace: 'mindspace',
      title: '个人价值场',
      component: ValuesPlaceholderPage,
    },
    {
      targetId: 'mindspace.commitments',
      ownerSpace: 'mindspace',
      title: '承诺清单',
      component: CommitmentsPlaceholderPage,
    },
  ],
};
