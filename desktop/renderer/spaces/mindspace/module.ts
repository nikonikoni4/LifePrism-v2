import { Compass } from 'lucide-react';
import { PrincipleHome } from './HomeCard';
import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import './widgets.css';

const LazyMindSpaceEntry = lazy(() => import('./MindSpaceEntryPage'));

export const mindspaceSpace: ModuleDeclaration = {
  moduleId: 'space-mindspace',
  widgets: [
    {
      kind: 'principle',
      title: '价值与承诺',
      icon: Compass,
      detail: '个人价值、行动或生效承诺',
      sizes: ['s', 'm'],
      views: { home: { size: 's' } },
      create: (id, size) => ({ id, kind: 'principle', source: 'values', size: size === 'm' ? 'm' : 's' }),
      component: PrincipleHome,
    },
  ],
  targets: [
    {
      targetId: 'mindspace.entry',
      ownerSpace: 'mindspace',
      title: '心灵空间',
      component: LazyMindSpaceEntry,
    },
  ],
};
