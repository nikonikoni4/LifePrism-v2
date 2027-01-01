import { useState } from 'react';
import { Trash2, Edit2, Plus, Check, X as XIcon, Ban, CircleCheck } from 'lucide-react';

import type { Category, Destination } from '@bridge/activity';
import { useEdit, type TreeItem, type DisplayCategory, message } from './data';
import { Dialog } from './Dialog';
const CategorySettingsTab = ({ categories }: { categories: TreeItem[] }) => {
  const [selectedCatId, setSelectedCatId] = useState<string>(categories[0]?.id || '');

  // Edit State for L1 Category
  const [editingCatId, setEditingCatId] = useState<string | null>(null);
  const [editCatName, setEditCatName] = useState('');

  // Edit State for L2 Sub-category
  const [editingSubId, setEditingSubId] = useState<string | null>(null);
  const [editSubName, setEditSubName] = useState('');

  // Add State
  const [newSubName, setNewSubName] = useState('');

  // Color Picker State
  const [colorPickerCatId, setColorPickerCatId] = useState<string | null>(null);

  const activeCategory = categories.find((c) => c.id === selectedCatId) || categories[0];
  // Tailwind CSS 500 series color palette
  const PRESET_COLORS = [
    '#EF4444', // red-500
    '#F97316', // orange-500
    '#EAB308', // yellow-500
    '#22C55E', // green-500
    '#14B8A6', // teal-500
    '#06B6D4', // cyan-500
    '#3B82F6', // blue-500
    '#6366F1', // indigo-500
    '#A855F7', // purple-500
    '#EC4899', // pink-500
  ];

  const edit = useEdit();
  const [removing, setRemoving] = useState<Category | null>(null);
  const [dest, setDest] = useState<Destination | null>(null);
  const [creating, setCreating] = useState(false);
  const [name, setName] = useState('');
  const save = (cat: DisplayCategory, patch: Partial<Category>, done?: () => void) => {
    const { id, name, parent_id, color, enabled } = { ...cat, color: cat.storedColor, ...patch };
    edit.mutate(
      { kind: 'saveCategory', data: { id, name, parent_id, color, enabled } },
      { onSuccess: () => done?.() },
    );
  };
  const handleAddCategory = () => {
    setName('');
    edit.reset();
    setCreating(true);
  };
  const add = (parent: TreeItem | null, label: string) => {
    if (!label.trim() || edit.isPending) return;
    edit.mutate(
      {
        kind: 'saveCategory',
        data: {
          id: null,
          parent_id: parent?.id ?? null,
          name: label.trim(),
          color: parent?.storedColor ?? PRESET_COLORS[categories.length % PRESET_COLORS.length]!,
          enabled: true,
        },
      },
      {
        onSuccess: (id) => {
          if (!parent && typeof id === 'string') {
            setSelectedCatId(id);
            setCreating(false);
          } else setNewSubName('');
        },
      },
    );
  };
  const handleAddSubCategory = () => {
    if (activeCategory) add(activeCategory, newSubName);
  };
  const remove = (cat: Category) => {
    edit.reset();
    setRemoving(cat);
    setDest(null);
  };
  const available = categories.filter((c) => c.id !== removing?.id);
  return (
    <div
      className="flex h-full [overflow-wrap:anywhere] divide-x divide-gray-100"
      onClick={() => setColorPickerCatId(null)}
    >
      {/* Left Column: L1 Categories */}
      <div className="w-1/3 min-w-[226px] lg:min-w-[250px] bg-gray-50/50 flex flex-col p-3 lg:p-6">
        <h3 className="text-xs font-bold text-slate-400 uppercase tracking-widest mb-4 px-2">主分类</h3>

        <div className="flex-1 space-y-2 overflow-y-auto">
          {categories.map((cat) => {
            const isEditing = editingCatId === cat.id;
            const isSelected = activeCategory?.id === cat.id;

            return (
              <div
                key={cat.id}
                onClick={() => !isEditing && setSelectedCatId(cat.id)}
                className={`group flex items-center justify-between p-3 rounded-xl cursor-pointer border transition-all ${
                  isSelected
                    ? 'bg-white border-blue-200 shadow-sm ring-1 ring-blue-100'
                    : 'bg-transparent border-transparent hover:bg-white hover:border-gray-200'
                }`}
              >
                {isEditing ? (
                  <div className="flex items-center gap-2 w-full" onClick={(e) => e.stopPropagation()}>
                    <input
                      value={editCatName}
                      onChange={(e) => setEditCatName(e.target.value)}
                      className="w-full bg-white border border-blue-300 rounded px-2 py-1 text-sm focus:outline-none"
                      autoFocus
                    />
                    <button
                      onClick={() => save(cat, { name: editCatName }, () => setEditingCatId(null))}
                      className="p-1 text-green-600 hover:bg-green-50 rounded"
                    >
                      <Check size={14} />
                    </button>
                    <button
                      onClick={() => setEditingCatId(null)}
                      className="p-1 text-gray-400 hover:bg-gray-100 rounded"
                    >
                      <XIcon size={14} />
                    </button>
                  </div>
                ) : (
                  <>
                    <div className="flex items-center gap-3">
                      <div className="relative">
                        <button
                          onClick={(e) => {
                            e.stopPropagation();
                            setColorPickerCatId(colorPickerCatId === cat.id ? null : cat.id);
                          }}
                          className="w-5 h-5 rounded-full border border-black/10 shadow-inner flex-shrink-0 cursor-pointer hover:ring-2 hover:ring-blue-300 hover:ring-offset-1 transition-all"
                          style={{ backgroundColor: cat.color }}
                          title="更改颜色"
                        />

                        {/* Color Picker Popup */}
                        {colorPickerCatId === cat.id && (
                          <div
                            className="absolute left-0 top-8 z-50 bg-white rounded-xl shadow-xl border border-gray-200 p-3 animate-fade-in min-w-max"
                            onClick={(e) => e.stopPropagation()}
                          >
                            <div className="grid grid-cols-5 gap-2 w-max">
                              {PRESET_COLORS.map((color) => (
                                <button
                                  key={color}
                                  onClick={() => save(cat, { color }, () => setColorPickerCatId(null))}
                                  className="w-7 h-7 rounded-full border-2 border-transparent hover:border-blue-400 hover:scale-110 transition-all shadow-sm flex-shrink-0"
                                  style={{ backgroundColor: color }}
                                  title={color}
                                />
                              ))}
                            </div>
                          </div>
                        )}
                      </div>
                      <span className={`font-semibold ${isSelected ? 'text-slate-900' : 'text-slate-600'}`}>
                        {cat.name}
                      </span>
                    </div>
                    <div
                      className={`flex items-center gap-1 opacity-0 group-focus-within:opacity-100 ${isSelected ? 'opacity-100' : 'group-hover:opacity-100'} transition-opacity`}
                    >
                      <button
                        onClick={(e) => {
                          e.stopPropagation();
                          setEditingCatId(cat.id);
                          setEditCatName(cat.name);
                        }}
                        className="p-1.5 text-slate-400 hover:text-blue-600 hover:bg-blue-50 rounded-lg"
                        title="编辑"
                      >
                        <Edit2 size={14} />
                      </button>
                      <button
                        onClick={(e) => {
                          e.stopPropagation();
                          save(cat, { enabled: !cat.enabled });
                        }}
                        className={`p-1.5 rounded-lg ${!cat.enabled ? 'text-green-500 hover:text-green-600 hover:bg-green-50' : 'text-slate-400 hover:text-orange-600 hover:bg-orange-50'}`}
                        title={!cat.enabled ? '启用' : '停用'}
                      >
                        {!cat.enabled ? <CircleCheck size={14} /> : <Ban size={14} />}
                      </button>
                      <button
                        onClick={(e) => {
                          e.stopPropagation();
                          remove(cat);
                        }}
                        className="p-1.5 text-slate-400 hover:text-red-600 hover:bg-red-50 rounded-lg"
                        title="删除"
                      >
                        <Trash2 size={14} />
                      </button>
                    </div>
                  </>
                )}
              </div>
            );
          })}
        </div>

        <button
          onClick={handleAddCategory}
          className="mt-4 flex items-center justify-center gap-2 w-full py-3 bg-white border border-dashed border-gray-300 rounded-xl text-slate-500 font-bold text-sm hover:border-blue-400 hover:text-blue-600 hover:bg-blue-50 transition-all"
        >
          <Plus size={16} />
          新建主分类
        </button>
      </div>

      {/* Right Column: L2 Sub-categories */}
      <div className="flex-1 p-4 lg:p-8 flex flex-col bg-white min-w-0">
        {activeCategory ? (
          <>
            <div className="flex justify-between items-end mb-8 border-b border-gray-100 pb-6">
              <div>
                <span className="text-xs font-bold text-slate-400 uppercase tracking-widest">子分类管理</span>
                <div className="flex items-center gap-3 mt-1">
                  <h2 className="text-2xl font-bold text-slate-900" style={{ color: activeCategory.color }}>
                    {activeCategory.name}
                  </h2>
                  <span className="bg-gray-100 text-gray-500 text-xs font-bold px-2 py-1 rounded-md">
                    {activeCategory.subcategories.length} 个子分类
                  </span>
                </div>
              </div>
            </div>

            <div className="space-y-3 flex-1 overflow-y-auto pr-2">
              {(activeCategory.subcategories || []).map((sub) => {
                const isEditing = editingSubId === sub.id;
                return (
                  <div
                    key={sub.id}
                    className="flex items-center justify-between p-4 rounded-xl border border-gray-100 hover:border-gray-300 hover:shadow-sm transition-all group"
                  >
                    {isEditing ? (
                      <div className="flex items-center gap-2 w-full">
                        <input
                          value={editSubName}
                          onChange={(e) => setEditSubName(e.target.value)}
                          className="flex-1 bg-gray-50 border border-blue-300 rounded px-2 py-1 text-sm font-semibold focus:outline-none"
                          autoFocus
                        />
                        <button
                          onClick={() => save(sub, { name: editSubName }, () => setEditingSubId(null))}
                          className="p-2 text-green-600 hover:bg-green-50 rounded"
                        >
                          <Check size={16} />
                        </button>
                        <button
                          onClick={() => setEditingSubId(null)}
                          className="p-2 text-gray-400 hover:bg-gray-100 rounded"
                        >
                          <XIcon size={16} />
                        </button>
                      </div>
                    ) : (
                      <>
                        <span className="flex-1 font-semibold text-slate-700">{sub.name}</span>
                        <div className="flex items-center gap-2 opacity-0 group-hover:opacity-100 group-focus-within:opacity-100 transition-opacity">
                          <input
                            type="color"
                            title="子分类颜色"
                            className="w-4 h-5 cursor-pointer mr-3"
                            value={sub.color}
                            onChange={(e) => save(sub, { color: e.target.value })}
                          />
                          <button
                            onClick={() => {
                              setEditingSubId(sub.id);
                              setEditSubName(sub.name);
                            }}
                            className="p-2 text-slate-400 hover:text-blue-600 hover:bg-blue-50 rounded-lg"
                            title="编辑"
                          >
                            <Edit2 size={16} />
                          </button>
                          <button
                            onClick={() => save(sub, { enabled: !sub.enabled })}
                            className={`p-2 rounded-lg ${!sub.enabled ? 'text-green-500 hover:text-green-600 hover:bg-green-50' : 'text-slate-400 hover:text-orange-600 hover:bg-orange-50'}`}
                            title={!sub.enabled ? '启用' : '停用'}
                          >
                            {!sub.enabled ? <CircleCheck size={16} /> : <Ban size={16} />}
                          </button>
                          <button
                            onClick={() => remove(sub)}
                            className="p-2 text-slate-400 hover:text-red-600 hover:bg-red-50 rounded-lg"
                            title="删除"
                          >
                            <Trash2 size={16} />
                          </button>
                        </div>
                      </>
                    )}
                  </div>
                );
              })}
              {(activeCategory.subcategories || []).length === 0 && (
                <div className="text-center py-12 text-slate-400 italic">暂无子分类，可在下方添加。</div>
              )}
            </div>

            <div className="mt-6 pt-6 border-t border-gray-100">
              <label htmlFor="activity-new-subcategory" className="block text-xs font-bold text-slate-500 mb-2 uppercase">新建子分类</label>
              <div className="flex gap-3">
                <input
                  type="text"
                  id="activity-new-subcategory"
                  value={newSubName}
                  onChange={(e) => setNewSubName(e.target.value)}
                  onKeyDown={(e) => e.key === 'Enter' && !e.nativeEvent.isComposing && handleAddSubCategory()}
                  placeholder={`添加到「${activeCategory.name}」…`}
                  className="min-w-0 flex-1 bg-gray-50 border border-gray-200 rounded-xl px-3 py-3 text-sm font-medium focus:outline-none focus:ring-2 focus:ring-blue-100 focus:border-blue-300 transition-all"
                />
                <button
                  onClick={handleAddSubCategory}
                  disabled={!newSubName.trim()}
                  className="shrink-0 whitespace-nowrap px-4 disabled:opacity-50 bg-slate-900 text-white rounded-xl font-bold text-sm hover:bg-slate-800 transition-colors shadow-lg shadow-slate-200"
                >
                  添加
                </button>
              </div>
            </div>
          </>
        ) : (
          <div className="flex items-center justify-center h-full text-slate-400">请选择要管理的主分类</div>
        )}
      </div>

      {!removing && !creating && edit.error && (
        <div role="alert" className="absolute bottom-4 text-sm text-red-600">
          {message(edit.error)}
        </div>
      )}
      {creating && (
        <Dialog
          title="新建主分类"
          action="新建"
          error={edit.error}
          busy={edit.isPending}
          disabled={!name.trim()}
          onCancel={() => {
            edit.reset();
            setCreating(false);
          }}
          onConfirm={() => add(null, name)}
        >
          <input
            className="rounded-lg border border-gray-200 p-3 w-full"
            placeholder="分类名称"
            value={name}
            maxLength={80}
            onChange={(e) => setName(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Enter' && !e.nativeEvent.isComposing) add(null, name);
            }}
          />
        </Dialog>
      )}
      {removing && (
        <Dialog
          title={'删除分类「' + removing.name + '」？'}
          danger
          action="确认删除"
          error={edit.error}
          busy={edit.isPending}
          onCancel={() => {
            setRemoving(null);
            edit.reset();
          }}
          onConfirm={() =>
            edit.mutate(
              { kind: 'removeCategory', data: { id: removing.id, target: dest } },
              { onSuccess: () => setRemoving(null) },
            )
          }
        >
          <p>{!removing.parent_id && '下属子分类将一并删除。'}已有活动和映射需要转移到其他分类。</p>
          <select
            aria-label="替代主分类"
            className="w-full rounded-lg border border-gray-200 p-2"
            value={dest?.category_id ?? ''}
            onChange={(e) =>
              setDest(e.target.value ? { category_id: e.target.value, subcategory_id: null } : null)
            }
          >
            <option value="">无关联记录，直接删除</option>
            {available.map((c) => (
              <option key={c.id} value={c.id}>
                {c.name}
              </option>
            ))}
          </select>
          {dest && (
            <select
              aria-label="替代子分类"
              className="w-full rounded-lg border border-gray-200 p-2"
              value={dest.subcategory_id ?? ''}
              onChange={(e) => setDest({ ...dest, subcategory_id: e.target.value || null })}
            >
              <option value="">仅主分类</option>
              {available
                .find((c) => c.id === dest.category_id)
                ?.subcategories.filter((c) => c.id !== removing.id)
                .map((c) => (
                  <option key={c.id} value={c.id}>
                    {c.name}
                  </option>
                ))}
            </select>
          )}
        </Dialog>
      )}
    </div>
  );
};

export default CategorySettingsTab;
