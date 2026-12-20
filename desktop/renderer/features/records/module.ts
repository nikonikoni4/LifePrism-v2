import { RecordsPage } from './index';
import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { extension, reportViews } from '@renderer/shared/widgets';
import { Bookmark } from 'lucide-react';
import { RecordHome, HomeSettings } from './home/Widgets';
import { RecordReport, ReportSettings } from './ReportCard';
import './widgets.css';

export const recordsModule: ModuleDeclaration = {
  moduleId: 'records',
  widgets: [
    {
      kind: 'record',
      title: '自定义记录',
      icon: Bookmark,
      detail: '最近记录、数值趋势或照片回顾，可重复添加',
      repeatable: true,
      configureOnAdd: true,
      settings: HomeSettings,
      sizes: ['s', 'm'],
      views: { home: { size: 's', order: 40 } },
      create: (id, size) => ({ id, kind: 'record', config: null, size: size === 'm' ? 'm' : 's' }),
      component: RecordHome,
    },
    {
      ...extension('records.list'),
      title: '自定义记录',
      icon: Bookmark,
      detail: '查看所选时间的手记，可绑定记录类型并重复添加',
      repeatable: true,
      configureOnAdd: true,
      settings: ReportSettings,
      sizes: ['s', 'm'],
      views: reportViews('s'),
      component: RecordReport,
    },
  ],
  targets: [
    {
      targetId: 'records.home',
      ownerSpace: 'records',
      title: '自定义记录',
      component: RecordsPage,
    },
  ],
  lifecycle: {
    onDataChanged(event, client) {
      if (event.scope === 'records') {
        void client.invalidateQueries({ queryKey: ['records', event.instanceId] });
      }
    },
  },
};
