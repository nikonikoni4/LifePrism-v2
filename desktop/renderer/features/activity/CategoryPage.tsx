import { useCategories, message } from './data';
import CategorySettingsTab from './CategorySettingsTab';
import { ReviewTab } from './ReviewTab';
const pages = {
  settings: '分类设置',
  review: '数据审核',
  mapCache: '映射缓存',
};
export default function CategoryPage({
  activeTab,
  review,
}: {
  activeTab: keyof typeof pages;
  review?: { id: string; day: string };
}) {
  const title = pages[activeTab];
  const { categories, query } = useCategories();
  if (query.isPending) return <p role="status" className="p-10">正在加载分类…</p>;
  if (query.error)
    return (
      <p className="p-10 text-red-600" role="alert">
        {message(query.error)} <button onClick={() => query.refetch()}>重试</button>
      </p>
    );
  return (
    <div className="max-w-[1600px] w-full px-6 xl:px-16 py-5 lg:py-7 bg-[#F9FAFB] mx-auto h-full flex flex-col">
      <div className="mb-4 shrink-0">
        <h1 className="text-2xl font-bold text-slate-900 tracking-tight">{title}</h1>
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
