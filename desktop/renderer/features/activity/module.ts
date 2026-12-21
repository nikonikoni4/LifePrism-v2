import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { lazy } from 'react';
import { extension, reportViews } from '@renderer/shared/widgets';
import { ChartLine, ChartPie, Monitor } from 'lucide-react';
import { ActivityCard } from './ActivityCard';
import './widgets.css';

const TrendCard = lazy(() => import('./report/TrendCard'));
const DistributionCard = lazy(() => import('./report/DistributionCard'));
const ActivityPage = lazy(() => import('./ActivityPage').then((mod) => ({ default: mod.ActivityPage })));
export const activityModule: ModuleDeclaration = {
  moduleId: 'activity',
  widgets: [
    {
      kind: 'activity',
      title: '电脑活动',
      icon: Monitor,
      detail: '主分类、子分类和应用的活跃时长',
      sizes: ['l', 'm'],
      views: { home: { size: 'l', order: 30 } },
      create: (id, size) => ({ id, kind: 'activity', size: size === 'm' ? 'm' : 'l' }),
      component: ActivityCard,
    },
    {
      ...extension('activity.trend'),
      title: '电脑活动趋势',
      icon: ChartLine,
      detail: '按小时或按天查看各分类活跃时长',
      sizes: ['l', 'm'],
      views: reportViews('l', 10, 'm'),
      component: TrendCard,
    },
    {
      ...extension('activity.distribution'),
      title: '时间分配',
      icon: ChartPie,
      detail: '查看主分类、子分类和应用的时间占比',
      sizes: ['l', 'm'],
      views: reportViews('l', 20),
      component: DistributionCard,
    },
  ],
  targets: [
    { targetId: 'activity.home', ownerSpace: 'activity', title: '时间', component: ActivityPage },
  ],
  lifecycle: {
    onDataChanged(event, queryClient) {
      if (event.scope === 'time_blocks') {
        void queryClient.invalidateQueries({ queryKey: ['timeBlocks'] });
      }
    },
  },
};
