import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { useState } from 'react';
import { ArrowLeft, Clock, Tag, LayoutDashboard, Database, ListChecks, PanelLeft } from 'lucide-react';
import './activity.css';
import type { PageComponentProps } from '@renderer/shared/navigation';
import Timeline from './Timeline';
import CategoryPage from './CategoryPage';
import { Dashboard } from './Dashboard';
import { useClassification } from './ClassificationAction';

const navItems = [
  { id: 'overview', label: '概览', icon: LayoutDashboard },
  { id: 'timeline', label: '时间线', icon: Clock },
  { id: 'settings', label: '分类设置', icon: Tag },
  { id: 'review', label: '数据审核', icon: ListChecks },
  { id: 'mapCache', label: '映射缓存', icon: Database },
] as const;
type Page = (typeof navItems)[number]['id'];

export function ActivityPage({ params, nav }: PageComponentProps<'activity.home'>) {
  const [currentPage, setPage] = useState<Page>(params.initialPage ?? 'timeline');
  const [isCollapsed, setCollapsed] = useState(false);
  const onToggle = () => setCollapsed(!isCollapsed);
  const ready = useBackendStatusStore((s) => s.status.state === 'ready');
  const { action, notice } = useClassification(nav);
  return (
    <div className="activity-space flex w-full h-full bg-[#F3F4F6] text-slate-800">
      <div
        className={`shrink-0 h-full w-20 ${isCollapsed ? 'md:w-20' : 'lg:w-64'} bg-white border-r border-gray-100 flex flex-col justify-between py-6 z-10 transition-all duration-300`}
      >
        {/* Logo Area */}
        <div className={`px-4 ${isCollapsed ? 'lg:px-4' : 'lg:px-6'} mb-10`}>
          <div
            className={`flex items-center ${isCollapsed ? 'flex-col gap-4 justify-center' : 'justify-between'}`}
          >
            <div className="flex items-center gap-3">
              <div
                className="activity-logo w-10 h-10 overflow-hidden shrink-0"
                role="img"
                aria-label="电脑监控标志"
              />
              <span
                className={`hidden ${isCollapsed ? '' : 'lg:block'} font-bold text-xl tracking-tight text-slate-800 whitespace-nowrap`}
              >
                电脑监控
              </span>
            </div>

            <button
              title={isCollapsed ? '展开侧栏' : '收起侧栏'}
              aria-expanded={!isCollapsed}
              onClick={onToggle}
              className={`text-slate-400 hover:text-slate-600 p-1.5 rounded-lg hover:bg-slate-50 transition-colors ${isCollapsed ? '' : 'hidden lg:block'}`}
            >
              <PanelLeft size={20} />
            </button>
          </div>
        </div>

        {/* Navigation */}
        <nav
          aria-label="电脑活动导航"
          className={`flex-1 space-y-1.5 ${isCollapsed ? 'px-2' : 'px-2 lg:px-6'}`}
        >
          {nav.canGoBack && (
            <button
              className="flex w-full items-center justify-center gap-3 py-3 rounded-2xl text-slate-500 hover:bg-gray-50"
              title={'返回' + nav.backLabel}
              aria-label={'返回' + nav.backLabel}
              onClick={nav.goBack}
            >
              <ArrowLeft size={21} />
              {!isCollapsed && <span className="hidden lg:block">返回{nav.backLabel}</span>}
            </button>
          )}
          {navItems.map((item) => {
            const isActive = currentPage === item.id;
            return (
              <button
                key={item.id}
                title={item.label}
                aria-label={item.label}
                aria-current={isActive ? 'page' : undefined}
                onClick={() => setPage(item.id)}
                className={`w-full flex items-center ${isCollapsed ? 'justify-center px-2' : 'justify-center lg:justify-start lg:gap-3 px-2 lg:px-4'} py-3.5 rounded-2xl transition-all duration-200 group ${
                  isActive
                    ? 'bg-blue-50 text-blue-600 shadow-sm ring-1 ring-blue-100'
                    : 'text-slate-500 hover:bg-gray-50 hover:text-slate-800'
                }`}
              >
                <item.icon
                  size={24}
                  strokeWidth={isActive ? 2.5 : 2}
                  className={`transition-colors shrink-0 ${isActive ? 'text-blue-600' : 'text-slate-400 group-hover:text-slate-600'}`}
                />
                <span
                  className={`hidden ${isCollapsed ? '' : 'lg:block'} font-medium ${isActive ? 'font-semibold' : ''}`}
                >
                  {item.label}
                </span>
              </button>
            );
          })}
        </nav>
      </div>
      <main className="flex-1 min-w-0 h-full relative">
        {ready && notice}
        {!ready ? null : currentPage === 'timeline' ? (
          <Timeline initialDay={params.day} />
        ) : currentPage === 'overview' ? (
          <Dashboard classification={action} />
        ) : (
          <CategoryPage key={currentPage} activeTab={currentPage} review={params.review} />
        )}
      </main>
    </div>
  );
}
