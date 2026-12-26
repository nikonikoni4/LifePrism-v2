import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { diaryKeys, invalidateDiaryQueries } from './api';
import { windowDiarySessionRegistry } from './editorSession';
import { extension, reportViews } from '@renderer/shared/widgets';
import { BookOpen } from 'lucide-react';
import { DiaryHome } from './HomeCard';
import { DiaryReport } from './ReportCard';
import './widgets.css';

const LazyDiaryPage = lazy(() => import('./DiaryPage'));

export const diaryModule: ModuleDeclaration = {
  moduleId: 'diary',
  widgets: [
    {
      kind: 'diary',
      title: '今日日记',
      icon: BookOpen,
      detail: '日记摘要或近七天写作情况',
      sizes: ['s', 'm'],
      views: { home: { size: 'm', order: 10 } },
      create: (id, size) => ({ id, kind: 'diary', size: size === 'm' ? 'm' : 's' }),
      component: DiaryHome,
    },
    {
      ...extension('diary.summary'),
      title: '日记',
      icon: BookOpen,
      detail: '查看当天日记和周期写作情况',
      sizes: ['s', 'm'],
      views: reportViews('s', 30),
      component: DiaryReport,
    },
  ],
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
        if (event.scope === 'diary' && !event.dates?.length) {
          void queryClient.invalidateQueries({ queryKey: diaryKeys.snapshotPrefix(event.instanceId) });
        }
      }
    },
    onInstanceChanging: (nextInstanceId) =>
      windowDiarySessionRegistry.prepareAndClearForInstanceChange(nextInstanceId),
    flushForQuit: () => windowDiarySessionRegistry.flushAllForQuit(),
  },
};
