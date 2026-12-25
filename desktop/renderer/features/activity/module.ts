import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { lazy } from 'react';
import { extension, reportViews } from '@renderer/shared/widgets';
import { ChartLine, ChartPie, Clock, Monitor } from 'lucide-react';
import { ActivityCard } from './ActivityCard';
import { TimelineHomeCard } from './TimelineHomeCard';
import './widgets.css';

const TrendCard = lazy(() => import('./report/TrendCard'));
const DistributionCard = lazy(() => import('./report/DistributionCard'));
const ActivityPage = lazy(() => import('./ActivityPage').then((mod) => ({ default: mod.ActivityPage })));
export const activityModule: ModuleDeclaration = {
  moduleId: 'activity',
  widgets: [
    {
      ...extension('activity.timeline'),
      title: '时间线',
      icon: Clock,
      detail: '最近 4 小时的时段记录与电脑活动',
      sizes: ['m'],
      views: { home: { size: 'm', order: 15 } },
      component: TimelineHomeCard,
    },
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
