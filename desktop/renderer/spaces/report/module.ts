import { lazy } from 'react';
import type { ModuleDeclaration } from '@renderer/shared/navigation';

const LazyReportPage = lazy(() => import('./ReportPage'));

export const reportSpace: ModuleDeclaration = {
  moduleId: 'space-report',
  targets: [
    {
      targetId: 'report.view',
      ownerSpace: 'report',
      title: '回顾中心',
      component: LazyReportPage,
    },
  ],
};
