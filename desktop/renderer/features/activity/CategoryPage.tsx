import { useCategories, message } from './data';
import CategorySettingsTab from './CategorySettingsTab';
import { ReviewTab } from './ReviewTab';
const pages = {
  settings: ['分类设置', '管理主分类、子分类和显示颜色。'],
  review: ['数据审核', '查看活动记录，核对并修改分类。'],
  mapCache: ['映射缓存', '管理应用和窗口标题对应的分类规则。'],
};
export default function CategoryPage({
  activeTab,
  review,
}: {
  activeTab: keyof typeof pages;
  review?: { id: string; day: string };
}) {
  const [title, description] = pages[activeTab];
  const { categories, query } = useCategories();
  if (query.isPending) return <p className="p-10">正在加载分类…</p>;
  if (query.error)
    return (
      <p className="p-10 text-red-600" role="alert">
        {message(query.error)} <button onClick={() => query.refetch()}>重试</button>
      </p>
    );
  return (
    <div className="max-w-[1600px] w-full px-6 xl:px-16 pt-10 pb-[60px] bg-[#F9FAFB] mx-auto h-full flex flex-col">
      <div className="mb-8 shrink-0">
        <h1 className="text-3xl font-bold text-slate-900 tracking-tight">{title}</h1>
        <p className="text-slate-500 mt-1 font-medium">{description}</p>
      </div>
      {/* Tab Content */}
      <div className="flex-1 min-h-0 bg-white rounded-3xl shadow-sm border border-gray-100 overflow-hidden flex flex-col">
        {activeTab === 'settings' ? (
          <CategorySettingsTab categories={categories} />
        ) : (
          <ReviewTab
            categories={categories}
            mappings={activeTab === 'mapCache'}
            review={activeTab === 'review' ? review : undefined}
          />
        )}
      </div>
    </div>
  );
}
