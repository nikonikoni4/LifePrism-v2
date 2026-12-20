import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { invalidateMoodQueries } from './api';
import { extension, reportViews } from '@renderer/shared/widgets';
import { Smile } from 'lucide-react';
import { MoodHome } from './HomeCard';
import { MoodReport } from './ReportCard';
import './widgets.css';

const LazyMoodPage = lazy(() => import('./MoodPage'));

export const moodModule: ModuleDeclaration = {
  moduleId: 'mood',
  widgets: [
    {
      kind: 'mood',
      title: '今日心情',
      icon: Smile,
      detail: '最近心情或一天的变化',
      sizes: ['s', 'm'],
      views: { home: { size: 's', order: 20 } },
      create: (id, size) => ({ id, kind: 'mood', size: size === 'm' ? 'm' : 's' }),
      component: MoodHome,
    },
    {
      ...extension('mood.summary'),
      title: '心情',
      icon: Smile,
      detail: '查看每天的心情和感受',
      sizes: ['s', 'm'],
      views: reportViews('s', 40),
      component: MoodReport,
    },
  ],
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
