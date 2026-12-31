import { useState, useEffect, useRef } from 'react';
import { useQuery } from '@tanstack/react-query';
import {
  Search,
  Filter,
  Trash2,
  ChevronLeft,
  ChevronRight,
  Loader2,
  Edit3,
  X,
  ArrowUp,
  ArrowDown,
  Globe,
  AppWindow,
  HelpCircle,
} from 'lucide-react';
import { requestActivity } from '@renderer/platform/activityAdapter';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { isoToLocalDateKey, useToday } from '@renderer/shared/time';
import { Dialog } from './Dialog';
import { bounds, clock, duration, formatDuration, message, useEdit, type TreeItem } from './data';

type SortField = 'duration' | 'timestamp';
const size = 50;
type Selection = { ids: string[]; keys: { app: string; title: string }[]; remove: boolean };
export function ReviewTab({
  categories, mappings, review,
}: { categories: TreeItem[]; mappings: boolean; review?: { id: string; day: string } }) {
  const [focus, setFocus] = useState(review?.id);
  const today = useToday();
  const prevTodayRef = useRef(today);
  const [dateRange, setDateRange] = useState<{ start: string; end: string }>({
    start: review?.day ?? today,
    end: review?.day ?? today,
  });
  useEffect(() => {
    const prev = prevTodayRef.current;
    if (prev !== today) {
      prevTodayRef.current = today;
      if (!focus) {
        setDateRange((r) => (r.start === prev && r.end === prev ? { start: today, end: today } : r));
      }
    }
  }, [today, focus]);
  const [currentPage, setCurrentPage] = useState(1);
  const [searchTerm, setSearchTerm] = useState('');
  const [appTypeFilter, setAppTypeFilter] = useState<'all' | 'multi' | 'single'>('all');
  const [showUncategorized, setShowUncategorized] = useState(false);
  const [categoryFilter, setCategoryFilter] = useState('');
  const [sort, setSort] = useState<SortField>('duration');
  const [desc, setDesc] = useState(true);
  const [selectedIds, setSelectedIds] = useState(new Set<string>());
  const [selection, setSelection] = useState<Selection | null>(null);
  const [category, setCategory] = useState('');
  const [sub, setSub] = useState('');
  const [remember, setRemember] = useState(false);
  const [syncHistory, setSyncHistory] = useState(false);
  const [syncStart, setSyncStart] = useState('');
  const [syncEnd, setSyncEnd] = useState('');
  const edit = useEdit();
  const page = { offset: (currentPage - 1) * size, limit: size, search: searchTerm };
  const valid = !!(dateRange.start && dateRange.end && dateRange.start <= dateRange.end);
  const logs = useQuery({
    queryKey: ['activity', 'review', page, dateRange, categoryFilter, showUncategorized, sort, desc, focus],
    enabled: !mappings && valid,
    queryFn: () =>
      requestActivity({
        kind: 'logs',
        data: {
          ...page,
          ...bounds(dateRange.start, dateRange.end),
          ...(focus ? { activity_id: focus } : {}),
          category: showUncategorized ? '' : categoryFilter || null,
          sub: null,
          order: sort === 'duration' ? (desc ? 'longest' : 'shortest') : desc ? 'recent' : 'oldest',
        },
      }),
  });
  const cache = useQuery({
    queryKey: ['activity', 'mappings', page, appTypeFilter],
    enabled: mappings,
    queryFn: () => requestActivity({ kind: 'mappings', data: { ...page, mode: appTypeFilter } }),
  });
  const query = mappings ? cache : logs;
  const invalid = !mappings && !valid;
  const error = invalid ? '请检查起止日期' : query.error ? message(query.error) : null;
  const isLoading = !invalid && query.isPending;
  const totalRecords = query.data?.total ?? 0;
  const totalPages = Math.ceil(totalRecords / size);
  const activities = (logs.data?.items ?? []).map((item) => ({ ...item, duration: duration(item) }));
  const rules = (cache.data?.items ?? []).map((item) => {
    const parent = categories.find((c) => c.id === item.category_id);
    const child = parent?.subcategories.find((s) => s.id === item.subcategory_id);
    return {
      ...item,
      id: JSON.stringify([item.app, item.title]),
      category: parent?.name,
      sub_category: child?.name,
      state: parent?.enabled && child?.enabled !== false ? 1 : 0,
    };
  });
  const filteredRecords = mappings ? rules : activities;
  useEffect(() => {
    setSelectedIds(new Set());
  }, [currentPage, searchTerm, categoryFilter, showUncategorized, dateRange, appTypeFilter, sort, desc]);
  useEffect(() => {
    if (query.data && currentPage > Math.max(1, totalPages)) setCurrentPage(Math.max(1, totalPages));
  }, [query.data, currentPage, totalPages]);
  const handleSort = (field: SortField) => {
    setDesc(sort === field ? !desc : true);
    setSort(field);
    setCurrentPage(1);
  };
  const renderSortIcon = (field: SortField) =>
    sort !== field ? null : desc ? (
      <ArrowDown className="inline" size={14} />
    ) : (
      <ArrowUp className="inline" size={14} />
    );
  const handleSelectOne = (id: string) =>
    setSelectedIds((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  const handleSelectAll = () =>
    setSelectedIds(
      selectedIds.size === filteredRecords.length ? new Set() : new Set(filteredRecords.map((r) => r.id)),
    );
  const getCategoryColor = (id: string | null) => categories.find((c) => c.id === id)?.color ?? '#cbd5e1';
  const open = (remove: boolean, ids = [...selectedIds]) => {
    const rows = filteredRecords.filter((r) => ids.includes(r.id));
    if (!rows.length) return;
    const first = rows.length === 1 ? rows[0] : undefined;
    setCategory(first?.category_id ?? '');
    setSub(first?.subcategory_id ?? '');
    setRemember(false);
    setSyncHistory(false);
    setSyncStart('');
    setSyncEnd('');
    edit.reset();
    setSelection({
      ids: rows.map((r) => r.id),
      keys: rows.map(({ app, title }) => ({ app, title })),
      remove,
    });
  };
  const handleDelete = (id: string) => open(true, [id]);
  const handleBatchDelete = () => open(true);
  const isProcessing = edit.isPending;
  const finish = () => {
    setSelectedIds(new Set());
    setSelection(null);
  };
  const update = (id: string, category_id: string, subcategory_id = '') => {
    if (category_id)
      edit.mutate({
        kind: 'labels',
        data: {
          ids: [id],
          target: { category_id, subcategory_id: subcategory_id || null },
          remember: false,
        },
      });
  };
  const submit = () => {
    if (!selection) return;
    const { remove, ids, keys } = selection;
    const target = { category_id: category, subcategory_id: sub || null };
    const sync =
      !remove && syncHistory
        ? {
            start: syncStart ? bounds(syncStart).start : null,
            end: syncEnd ? bounds(syncEnd).end : null,
          }
        : undefined;
    if (mappings)
      edit.mutate(
        remove
          ? { kind: 'removeMappings', data: { keys } }
          : { kind: 'editMappings', data: { keys, target, ...(sync ? { sync } : {}) } },
        { onSuccess: finish },
      );
    else
      edit.mutate(
        remove
          ? { kind: 'remove', data: { ids } }
          : {
              kind: 'labels',
              data: { ids, target, remember, ...(sync ? { sync } : {}) },
            },
        { onSuccess: finish },
      );
  };
  const syncInvalid = syncHistory && !!syncStart && !!syncEnd && syncStart > syncEnd;
  const [appName, setAppName] = useState('');
  const [settingsError, setSettingsError] = useState('');
  const [savingApp, setSavingApp] = useState(false);
  const addApp = async () => {
    setSavingApp(true);
    setSettingsError('');
    try {
      const { config } = await requestSettings({ kind: 'classification' });
      const name = appName
        .trim()
        .toLowerCase()
        .replace(/\.exe$/, '');
      if (!name) throw new Error('请填写应用名称');
      if (!config.multipurpose.some((x) => x.toLowerCase().replace(/\.exe$/, '') === name)) {
        await requestSettings({
          kind: 'setClassification',
          data: { ...config, multipurpose: [...config.multipurpose, name] },
        });
      }
      setAppName('');
    } catch (e) {
      setSettingsError(e instanceof Error ? (message(e) ?? '保存失败') : '保存失败');
    } finally {
      setSavingApp(false);
    }
  };
  return (
    <div className="@container flex flex-col h-full">
      {focus && (
        <div className="flex items-center gap-4 bg-blue-50 px-5 py-2 text-sm text-slate-600">
          正在查看关联的活动
          <button
            className="text-blue-600"
            onClick={() => {
              setFocus(undefined);
              setSelectedIds(new Set());
              setSearchTerm('');
              setCategoryFilter('');
              setShowUncategorized(false);
            }}
          >
            取消定位
          </button>
        </div>
      )}
      {mappings ? (
        <div className="p-6 border-b border-gray-100 flex flex-col flex-wrap xl:flex-row gap-3 justify-between items-center bg-gray-50/50">
          <div className="flex items-center gap-3 w-full flex-1 min-w-0">
            {/* Search */}
            <div className="relative flex-1 xl:w-80">
              <Search size={16} className="absolute left-3 top-1/2 -translate-y-1/2 text-gray-400" />
              <input
                type="text"
                maxLength={256}
                aria-label="搜索应用名称或窗口标题" placeholder="搜索应用名称或窗口标题…"
                value={searchTerm}
                onChange={(e) => {
                  setSearchTerm(e.target.value);
                  setCurrentPage(1);
                }}
                className="w-full pl-9 pr-4 py-2 bg-white border border-gray-200 rounded-xl text-sm focus:outline-none focus:ring-2 focus:ring-blue-100 focus:border-blue-300"
              />
            </div>
          </div>

          <div className="flex items-center gap-3 ml-auto justify-end">
            {/* App Type Filter */}
            <div className="bg-gray-100 p-1 rounded-lg inline-flex text-xs font-semibold">
              <button
                onClick={() => {
                  setAppTypeFilter('all');
                  setCurrentPage(1);
                }}
                className={`px-3 py-1.5 rounded-md transition-all ${
                  appTypeFilter === 'all'
                    ? 'bg-white text-slate-900 shadow-sm'
                    : 'text-slate-500 hover:text-slate-700'
                }`}
              >
                全部
              </button>
              <button
                onClick={() => {
                  setAppTypeFilter('multi');
                  setCurrentPage(1);
                }}
                className={`px-3 py-1.5 rounded-md transition-all flex items-center gap-1 ${
                  appTypeFilter === 'multi'
                    ? 'bg-white text-slate-900 shadow-sm'
                    : 'text-slate-500 hover:text-slate-700'
                }`}
              >
                <Globe size={12} />
                多用途
              </button>
              <button
                onClick={() => {
                  setAppTypeFilter('single');
                  setCurrentPage(1);
                }}
                className={`px-3 py-1.5 rounded-md transition-all flex items-center gap-1 ${
                  appTypeFilter === 'single'
                    ? 'bg-white text-slate-900 shadow-sm'
                    : 'text-slate-500 hover:text-slate-700'
                }`}
              >
                <AppWindow size={12} />
                单用途
              </button>
            </div>

            <span className="text-sm text-slate-500">
              {appTypeFilter !== 'all' ? `${filteredRecords.length} / ` : ''}共 {totalRecords} 条记录
            </span>
          </div>
        </div>
      ) : (
        <div className="grid grid-cols-[auto_minmax(0,1fr)] @min-[850px]:grid-cols-[auto_minmax(0,20rem)_auto_1fr] items-center gap-x-3 gap-y-2 px-4 py-3 border-b border-gray-100 bg-gray-50/50">
          {/* Date Range Picker */}
          <div className="flex items-center bg-white border border-gray-200 rounded-xl px-2 h-9 text-sm font-medium text-slate-600 gap-1.5">
            <input
              type="date"
              aria-label="开始日期"
              value={dateRange.start}
              onChange={(e) => {
                setDateRange((prev) => ({ ...prev, start: e.target.value }));
                setCurrentPage(1);
              }}
              className="bg-transparent border-none focus:outline-none focus:ring-2 focus:ring-blue-100 rounded-lg p-1 text-slate-600 text-xs font-bold font-mono cursor-pointer hover:bg-gray-50 transition-colors"
            />
            <span className="text-gray-300">→</span>
            <input
              type="date"
              aria-label="结束日期"
              value={dateRange.end}
              onChange={(e) => {
                setDateRange((prev) => ({ ...prev, end: e.target.value }));
                setCurrentPage(1);
              }}
              className="bg-transparent border-none focus:outline-none focus:ring-2 focus:ring-blue-100 rounded-lg p-1 text-slate-600 text-xs font-bold font-mono cursor-pointer hover:bg-gray-50 transition-colors"
            />
          </div>

          {/* Search */}
          <div className="relative min-w-0">
            <Search size={16} className="absolute left-3 top-1/2 -translate-y-1/2 text-gray-400" />
            <input
              type="text"
              maxLength={256}
              aria-label="搜索应用名称或窗口标题" placeholder="搜索应用名称或窗口标题…"
              value={searchTerm}
              onChange={(e) => {
                setSearchTerm(e.target.value);
                setCurrentPage(1);
              }}
              className="w-full pl-9 pr-3 h-9 bg-white border border-gray-200 rounded-xl text-sm focus:outline-none focus:ring-2 focus:ring-blue-100 focus:border-blue-300"
            />
          </div>

          <select
            aria-label="按分类筛选"
            disabled={showUncategorized}
            className="h-9 w-28 truncate rounded-xl bg-white px-2 text-sm font-medium text-slate-600 border border-gray-200 disabled:opacity-50"
            value={categoryFilter}
            onChange={(e) => {
              setCurrentPage(1);
              setCategoryFilter(e.target.value);
            }}
          >
            <option value="">全部分类</option>
            {categories.map((c) => (
              <option key={c.id} value={c.id}>
                {c.name}
              </option>
            ))}
          </select>
          <div className="flex items-center gap-4 justify-self-end whitespace-nowrap">
            <span className="text-sm text-slate-500">共 {totalRecords} 条</span>
            <button
              type="button"
              role="switch"
              aria-checked={showUncategorized}
              className="flex items-center gap-2 cursor-pointer"
              onClick={() => {
                setShowUncategorized(!showUncategorized);
                setCurrentPage(1);
              }}
            >
              <span className="text-sm font-semibold text-slate-600">仅看未分类</span>
              <span
                className={`block w-11 h-6 rounded-full p-1 transition-colors ${showUncategorized ? 'bg-indigo-600' : 'bg-gray-200'}`}
              >
                <span
                  className={`block w-4 h-4 bg-white rounded-full shadow-sm transform transition-transform ${showUncategorized ? 'translate-x-5' : 'translate-x-0'}`}
                />
              </span>
            </button>
          </div>
        </div>
      )}
      {!selection && edit.error && (
        <p role="alert" className="text-red-600 text-sm px-4 py-2">
          {message(edit.error)}
        </p>
      )}
      {/* Batch Actions Bar - 固定在底部，不影响布局 */}
      {selectedIds.size > 0 && (
        <div className="fixed bottom-6 left-1/2 -translate-x-1/2 z-50 px-4 py-3 bg-white border border-gray-200 rounded-2xl shadow-xl flex items-center gap-4">
          <span className="text-sm font-semibold text-indigo-700">已选择 {selectedIds.size} 项</span>
          <button
            onClick={() => open(false)}
            disabled={isProcessing}
            className="px-4 py-2 bg-indigo-600 text-white text-sm font-medium rounded-lg hover:bg-indigo-700 disabled:opacity-50 flex items-center gap-2"
          >
            <Edit3 size={14} />
            批量修改分类
          </button>
          <button
            onClick={handleBatchDelete}
            disabled={isProcessing}
            className="px-4 py-2 bg-red-500 text-white text-sm font-medium rounded-lg hover:bg-red-600 disabled:opacity-50 flex items-center gap-2"
          >
            <Trash2 size={14} />
            批量删除
          </button>
          <button
            onClick={() => setSelectedIds(new Set())}
            className="px-4 py-2 text-slate-600 text-sm font-medium hover:bg-gray-100 rounded-lg flex items-center gap-2"
          >
            <X size={14} />
            取消选择
          </button>
        </div>
      )}

      {/* Loading State */}
      {isLoading && (
        <div role="status" aria-label="加载记录" className="flex-1 flex items-center justify-center">
          <Loader2 size={32} className="animate-spin text-blue-500" />
        </div>
      )}

      {/* Error State */}
      {error && !isLoading && (
        <div className="flex-1 flex items-center justify-center">
          <div className="text-center">
            <p role="alert" className="text-red-500 mb-2">{error}</p>
            {!invalid && (
              <button onClick={() => query.refetch()}
                className="px-4 py-2 bg-blue-500 text-white rounded-lg hover:bg-blue-600">
                重试
              </button>
            )}
          </div>
        </div>
      )}

      {!isLoading &&
        !error &&
        (!filteredRecords.length ? (
          <div role="status" className="flex-1 grid place-content-center justify-items-center gap-3 p-6 text-slate-500">
            {mappings ? <Search size={24} /> : <Filter size={24} />}
            <p>{mappings
                ? searchTerm || appTypeFilter !== 'all' ? '没有匹配的分类映射' : '还没有分类映射'
                : searchTerm || categoryFilter || showUncategorized || focus
                  ? '没有符合筛选条件的记录'
                  : '这段时间暂无电脑活动'}</p>
            {(searchTerm || categoryFilter || showUncategorized || appTypeFilter !== 'all') && (
              <button type="button" className="rounded-lg px-3 py-2 text-sm text-blue-700 hover:bg-blue-50"
                onClick={() => {
                  setSearchTerm('');
                  setCategoryFilter('');
                  setShowUncategorized(false);
                  setAppTypeFilter('all');
                  setCurrentPage(1);
                }}>
                清除筛选
              </button>
            )}
          </div>
        ) : mappings ? (
          <div className="flex-1 overflow-auto lp-scrollbar-x">
            <table className="w-full text-left border-collapse @max-[920px]:[&_td]:px-2 @max-[920px]:[&_th]:px-2">
              <thead className="bg-gray-50 sticky top-0 z-10 whitespace-nowrap">
                <tr>
                  <th className="py-4 px-4 w-14 border-b border-gray-100">
                    <input
                      type="checkbox"
                      checked={selectedIds.size === filteredRecords.length && filteredRecords.length > 0}
                      aria-label="全选本页"
                      onChange={handleSelectAll}
                      className="w-5 h-5 rounded border-gray-300 text-blue-600 focus:ring-blue-500 cursor-pointer"
                    />
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-36">
                    应用
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-48">
                    应用描述
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100">
                    窗口标题
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-28">
                    主分类
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-28">
                    子分类
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-20">
                    <div className="flex items-center gap-1">
                      状态
                      <div className="relative group/tooltip">
                        <HelpCircle size={12} className="text-gray-400 cursor-help" />
                        <div className="absolute top-1/2 right-full -translate-y-1/2 mr-2 px-3 py-2 bg-slate-800 text-white text-xs rounded-lg opacity-0 invisible group-hover/tooltip:opacity-100 group-hover/tooltip:visible transition-all whitespace-nowrap z-50 shadow-lg">
                          分类停用后对应映射暂停生效
                          <div className="absolute top-1/2 left-full -translate-y-1/2 border-4 border-transparent border-l-slate-800"></div>
                        </div>
                      </div>
                    </div>
                  </th>
                  <th className="py-4 px-4 w-20 border-b border-gray-100"></th>
                </tr>
              </thead>
              <tbody className="divide-y divide-gray-50">
                {rules.map((record) => (
                  <tr key={record.id} className="hover:bg-slate-50/80 transition-colors group">
                    <td className="py-3 px-4">
                      <input
                        type="checkbox"
                        checked={selectedIds.has(record.id)}
                        aria-label={`选择 ${record.app} ${record.title || ''}`}
                        onChange={() => handleSelectOne(record.id)}
                        className="w-5 h-5 rounded border-gray-300 text-blue-600 focus:ring-blue-500 cursor-pointer"
                      />
                    </td>
                    <td className="py-3 px-4">
                      <div
                        className="text-sm font-semibold text-slate-900 truncate max-w-[130px]"
                        title={record.app}
                      >
                        {record.app}
                      </div>
                    </td>
                    <td className="py-3 px-4">
                      <div
                        className="text-sm text-slate-600 truncate max-w-[180px]"
                        title={record.description || ''}
                      >
                        {record.description || <span className="text-gray-400 italic">-</span>}
                      </div>
                    </td>
                    <td className="py-3 px-4">
                      <div className="text-sm text-slate-700 truncate max-w-[190px]" title={record.title}>
                        {record.title || '—'}
                      </div>
                    </td>
                    <td className="py-3 px-4">
                      <span className="inline-block px-2 py-1 bg-blue-50 text-blue-700 text-xs font-medium rounded-lg">
                        {record.category || '-'}
                      </span>
                    </td>
                    <td className="py-3 px-4">
                      <span className="inline-block px-2 py-1 bg-gray-100 text-gray-600 text-xs font-medium rounded-lg">
                        {record.sub_category || '-'}
                      </span>
                    </td>
                    <td className="py-3 px-4 whitespace-nowrap">
                      {record.state === 1 ? (
                        <span className="inline-flex items-center gap-1 px-2 py-1 bg-green-50 text-green-700 text-xs font-medium rounded-lg">
                          <span className="w-1.5 h-1.5 bg-green-500 rounded-full"></span>
                          启用
                        </span>
                      ) : (
                        <span className="inline-flex items-center gap-1 px-2 py-1 bg-red-50 text-red-600 text-xs font-medium rounded-lg">
                          <span className="w-1.5 h-1.5 bg-red-500 rounded-full"></span>
                          禁用
                        </span>
                      )}
                    </td>
                    <td className="py-3 px-4 text-right">
                      <div className="flex items-center gap-1 opacity-0 group-hover:opacity-100 group-focus-within:opacity-100 transition-opacity">
                        {!record.title && (
                          <button
                            title="设为多用途应用"
                            onClick={() => {
                              setSettingsError('');
                              setAppName(record.app);
                            }}
                            className="p-2 text-slate-400 hover:text-blue-500"
                          >
                            <Globe size={16} />
                          </button>
                        )}
                        <button
                          aria-label={`编辑 ${record.app} 的映射`}
                          onClick={() => open(false, [record.id])}
                          className="p-2 text-slate-400 hover:text-blue-500 hover:bg-blue-50 rounded-lg transition-colors"
                        >
                          <Edit3 size={16} />
                        </button>
                        <button
                          aria-label={`删除 ${record.app} ${record.title || ''} 的${mappings ? '映射' : '记录'}`}
                        onClick={() => handleDelete(record.id)}
                          className="p-2 text-slate-400 hover:text-red-500 hover:bg-red-50 rounded-lg transition-colors"
                        >
                          <Trash2 size={16} />
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ) : (
          <div className="flex-1 overflow-auto lp-scrollbar-x">
            <table className="activity-review-table w-full text-left border-collapse @max-[920px]:[&_td]:px-2 @max-[920px]:[&_th]:px-2">
              <thead className="bg-gray-50 sticky top-0 z-10 whitespace-nowrap">
                <tr>
                  <th className="py-4 px-4 w-14 border-b border-gray-100">
                    <input
                      type="checkbox"
                      checked={selectedIds.size === filteredRecords.length && filteredRecords.length > 0}
                      aria-label="全选本页"
                      onChange={handleSelectAll}
                      className="w-5 h-5 rounded border-gray-300 text-blue-600 focus:ring-blue-500 cursor-pointer"
                    />
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100">
                    应用
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100">
                    窗口标题
                  </th>
                  <th
                    className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-24 cursor-pointer hover:bg-gray-100 hover:text-slate-700 transition-colors select-none"
                    aria-sort={sort === 'duration' ? (desc ? 'descending' : 'ascending') : 'none'}
                  >
                    <button type="button" onClick={() => handleSort('duration')}>
                      时长{renderSortIcon('duration')}
                    </button>
                  </th>
                  <th
                    className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-32 cursor-pointer hover:bg-gray-100 hover:text-slate-700 transition-colors select-none"
                    aria-sort={sort === 'timestamp' ? (desc ? 'descending' : 'ascending') : 'none'}
                  >
                    <button type="button" onClick={() => handleSort('timestamp')}>
                      时间{renderSortIcon('timestamp')}
                    </button>
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-40">
                    主分类
                  </th>
                  <th className="py-4 px-4 text-xs font-bold text-slate-500 uppercase tracking-wider border-b border-gray-100 w-40">
                    子分类
                  </th>
                  <th className="py-4 px-4 w-16 border-b border-gray-100"></th>
                </tr>
              </thead>
              <tbody className="divide-y divide-gray-50">
                {activities.map((record) => (
                  <tr key={record.id} className="hover:bg-slate-50/80 transition-colors group">
                    <td className="py-4 px-4">
                      <input
                        type="checkbox"
                        checked={selectedIds.has(record.id)}
                        aria-label={`选择 ${record.app} ${record.title || ''}`}
                        onChange={() => handleSelectOne(record.id)}
                        className="w-5 h-5 rounded border-gray-300 text-blue-600 focus:ring-blue-500 cursor-pointer"
                      />
                    </td>
                    <td className="py-4 px-4">
                      <div className="flex items-start gap-3">
                        <div className="hidden @[920px]:flex w-9 h-9 rounded-lg bg-gray-100 items-center justify-center text-slate-600 font-bold text-sm border border-gray-200">
                          {record.app.charAt(0).toUpperCase()}
                        </div>
                        <div>
                          <div className="text-sm font-bold text-slate-900 break-all">{record.app}</div>
                        </div>
                      </div>
                    </td>
                    <td className="py-4 px-4">
                      <div
                        className="text-sm text-slate-600 font-medium truncate max-w-[124px] @[920px]:max-w-[190px]"
                        title={record.title}
                      >
                        {record.title || '—'}
                      </div>
                    </td>
                    <td className="py-4 px-4">
                      <div className="text-sm font-mono font-semibold text-slate-700 whitespace-nowrap">
                        {formatDuration(record.duration)}
                      </div>
                    </td>
                    <td className="py-4 px-4">
                      <div className="text-xs text-slate-500 font-mono min-w-[74px]">
                        {(() => {
                          const startDay = isoToLocalDateKey(record.started_at);
                          const endDay = isoToLocalDateKey(record.ended_at);
                          const showDate = dateRange.start !== dateRange.end || startDay !== endDay;
                          const startPrefix = showDate && startDay ? `${startDay.slice(5)} ` : '';
                          const endPrefix =
                            showDate && endDay && endDay !== startDay ? `${endDay.slice(5)} ` : '';
                          return `${startPrefix}${clock(record.started_at)} - ${endPrefix}${clock(record.ended_at)}`;
                        })()}
                      </div>
                    </td>
                    <td className="py-4 px-4">
                      <div className="relative">
                        <select
                          className="appearance-none w-full min-w-[92px] pl-3 pr-8 py-1.5 bg-white border border-gray-200 rounded-lg text-sm font-semibold text-slate-700 focus:outline-none focus:border-blue-400 cursor-pointer hover:bg-gray-50"
                          aria-label={`${record.app} ${record.title || ''} 的主分类`}
                          value={record.category_id || ''}
                          onChange={(e) => update(record.id, e.target.value)}
                        >
                          <option value="">请选择</option>
                          {categories.map((cat) => (
                            <option key={cat.id} value={cat.id}>
                              {cat.name}
                            </option>
                          ))}
                        </select>
                        <div className="absolute right-2 top-1/2 -translate-y-1/2 pointer-events-none">
                          <div
                            className="w-2 h-2 rounded-full"
                            style={{ backgroundColor: getCategoryColor(record.category_id) }}
                          ></div>
                        </div>
                      </div>
                    </td>
                    <td className="py-4 px-4">
                      <div className="relative">
                        <select
                          className="appearance-none w-full min-w-[72px] px-3 py-1.5 bg-gray-50 border border-transparent hover:border-gray-200 rounded-lg text-sm text-slate-600 focus:outline-none focus:bg-white focus:border-blue-400 cursor-pointer"
                          aria-label={`${record.app} ${record.title || ''} 的子分类`}
                          value={record.subcategory_id || ''}
                          onChange={(e) => update(record.id, record.category_id || '', e.target.value)}
                          disabled={!record.category_id}
                        >
                          <option value="">请选择</option>
                          {categories
                            .find((c) => c.id === record.category_id)
                            ?.subcategories?.map((sub) => (
                              <option key={sub.id} value={sub.id}>
                                {sub.name}
                              </option>
                            ))}
                        </select>
                      </div>
                    </td>
                    <td className="py-4 px-4 text-right whitespace-nowrap">
                      <button
                        title="修改并选择是否更新映射"
                        aria-label={`修改 ${record.app} ${record.title || ''} 的分类和映射`}
                        className="p-2 text-slate-400 hover:text-blue-500"
                        onClick={() => open(false, [record.id])}
                      >
                        <Edit3 size={16} />
                      </button>
                      <button
                        aria-label={`删除 ${record.app} ${record.title || ''} 的${mappings ? '映射' : '记录'}`}
                        onClick={() => handleDelete(record.id)}
                        className="p-2 text-slate-400 hover:text-red-500 hover:bg-red-50 rounded-lg transition-colors opacity-0 group-hover:opacity-100 group-focus-within:opacity-100"
                      >
                        <Trash2 size={16} />
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ))}
      {/* Pagination */}
      {!isLoading && !error && totalPages > 1 && (
        <div className="p-4 border-t border-gray-100 flex items-center justify-center gap-4">
          <button
            onClick={() => setCurrentPage((p) => Math.max(1, p - 1))}
            aria-label="上一页"
            disabled={currentPage === 1}
            className="p-2 rounded-lg hover:bg-gray-100 disabled:opacity-50 disabled:cursor-not-allowed"
          >
            <ChevronLeft size={20} />
          </button>
          <span className="text-sm text-slate-600">
            第 {currentPage} 页，共 {totalPages} 页
          </span>
          <button
            onClick={() => setCurrentPage((p) => Math.min(totalPages, p + 1))}
            aria-label="下一页"
            disabled={currentPage === totalPages}
            className="p-2 rounded-lg hover:bg-gray-100 disabled:opacity-50 disabled:cursor-not-allowed"
          >
            <ChevronRight size={20} />
          </button>
        </div>
      )}

      {selection && (
        <Dialog
          title={
            (selection.remove ? '删除' : '修改') + selection.ids.length + ' 条' + (mappings ? '映射' : '活动')
          }
          action={selection.remove ? '确认删除' : '保存修改'}
          busy={isProcessing}
          error={edit.error}
          disabled={!selection.remove && (!category || syncInvalid)}
          danger={selection.remove}
          onCancel={() => {
            setSelection(null);
            edit.reset();
          }}
          onConfirm={submit}
        >
          {selection.keys.length === 1 && (
            <p className="font-semibold">
              {selection.keys[0]?.app} · {selection.keys[0]?.title || '按应用匹配'}
            </p>
          )}
          {selection.remove ? (
            <p>
              {mappings ? '删除映射不会修改历史活动。' : '仅删除选中活动，保留分类映射。'}此操作无法撤销。
            </p>
          ) : (
            <>
              <select
                aria-label="主分类"
                className="w-full border border-gray-200 rounded-lg p-3"
                value={category}
                onChange={(e) => {
                  setCategory(e.target.value);
                  setSub('');
                }}
              >
                <option value="">选择主分类</option>
                {categories.map((c) => (
                  <option key={c.id} value={c.id}>
                    {c.name}
                  </option>
                ))}
              </select>
              <select
                aria-label="子分类"
                className="w-full border border-gray-200 rounded-lg p-3"
                value={sub}
                onChange={(e) => setSub(e.target.value)}
              >
                <option value="">仅主分类</option>
                {categories
                  .find((c) => c.id === category)
                  ?.subcategories.map((c) => (
                    <option key={c.id} value={c.id}>
                      {c.name}
                    </option>
                  ))}
              </select>
              {!mappings ? (
                <label className="flex gap-2">
                  <input type="checkbox" checked={remember} onChange={(e) => setRemember(e.target.checked)} />
                  同时更新分类映射，用于后续活动
                </label>
              ) : (
                <p>映射将用于后续活动。</p>
              )}
              <label className="flex gap-2">
                <input
                  type="checkbox"
                  checked={syncHistory}
                  onChange={(e) => setSyncHistory(e.target.checked)}
                />
                同步同类历史活动分类
              </label>
              {syncHistory && (
                <div className="space-y-2">
                  <div className="flex gap-2">
                    <label className="flex-1 text-xs text-slate-500">
                      开始日期（可选）
                      <input
                        type="date"
                        aria-label="同步开始日期"
                        className="mt-1 w-full px-3 py-2 border border-gray-200 rounded-lg text-sm text-slate-700"
                        value={syncStart}
                        onChange={(e) => setSyncStart(e.target.value)}
                      />
                    </label>
                    <label className="flex-1 text-xs text-slate-500">
                      结束日期（可选）
                      <input
                        type="date"
                        aria-label="同步结束日期"
                        className="mt-1 w-full px-3 py-2 border border-gray-200 rounded-lg text-sm text-slate-700"
                        value={syncEnd}
                        onChange={(e) => setSyncEnd(e.target.value)}
                      />
                    </label>
                  </div>
                  <p className="text-xs text-slate-400">
                    留空表示全部历史；单用途按应用匹配，多用途按应用和标题匹配。
                  </p>
                  {syncInvalid && (
                    <p role="alert" className="text-xs text-red-600">
                      结束日期不能早于开始日期。
                    </p>
                  )}
                </div>
              )}
            </>
          )}
        </Dialog>
      )}
      {appName && (
        <Dialog
          title="设为多用途应用？"
          action="确认"
          busy={savingApp}
          error={settingsError ? new Error(settingsError) : null}
          onCancel={() => setAppName('')}
          onConfirm={addApp}
        >
          <p>后续将按 {appName} 的窗口标题分别分类。可在设置中管理多用途应用。</p>
        </Dialog>
      )}
    </div>
  );
}
