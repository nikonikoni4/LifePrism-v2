import React, { useState } from 'react';
import { X, Trash2 } from 'lucide-react';
import type { CoreValue, ScenarioKind, ValueScenario } from './types';

const PIGMENT_PRESETS = [
  { label: '黛蓝', hex: '#2B4C6F' },
  { label: '松绿', hex: '#2D5A47' },
  { label: '赭石', hex: '#8F3D26' },
  { label: '琥珀', hex: '#85581F' },
  { label: '玄墨', hex: '#3D4249' },
  { label: '绛紫', hex: '#6B3B52' },
];

export type ValueModalMode =
  | { kind: 'create-value' }
  | { kind: 'edit-value'; value: CoreValue }
  | { kind: 'create-scenario'; value: CoreValue }
  | { kind: 'edit-scenario'; value: CoreValue; scenario: ValueScenario };

interface ValueEditorModalProps {
  mode: ValueModalMode;
  submitting: boolean;
  onClose: () => void;
  onSaveValue: (data: {
    valueId?: string;
    keyword: string;
    english: string;
    essence: string;
    accent: string;
  }) => Promise<void>;
  onDeleteValue: (valueId: string) => Promise<void>;
  onSaveScenario: (data: {
    scenarioId?: string;
    valueId: string;
    kind: ScenarioKind;
    context: string;
    commitment: string;
    practice: string;
  }) => Promise<void>;
  onDeleteScenario: (scenarioId: string) => Promise<void>;
}

export const ValueEditorModal: React.FC<ValueEditorModalProps> = ({
  mode,
  submitting,
  onClose,
  onSaveValue,
  onDeleteValue,
  onSaveScenario,
  onDeleteScenario,
}) => {
  const isValueMode = mode.kind === 'create-value' || mode.kind === 'edit-value';
  const editingValue = mode.kind === 'edit-value' ? mode.value : null;
  const editingScenario = mode.kind === 'edit-scenario' ? mode.scenario : null;

  const [keyword, setKeyword] = useState(editingValue?.keyword ?? '');
  const [english, setEnglish] = useState(editingValue?.english ?? '');
  const [essence, setEssence] = useState(editingValue?.essence ?? '');
  const [accent, setAccent] = useState(editingValue?.accent ?? '#2B4C6F');

  const [scKind, setScKind] = useState<ScenarioKind>(editingScenario?.kind ?? 'situation');
  const [scContext, setScContext] = useState(editingScenario?.context ?? '');
  const [scCommitment, setScCommitment] = useState(editingScenario?.commitment ?? '');
  const [scPractice, setScPractice] = useState(editingScenario?.practice ?? '');

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (submitting) return;
    if (isValueMode) {
      if (!keyword.trim()) return;
      await onSaveValue({
        valueId: editingValue?.id,
        keyword: keyword.trim(),
        english: english.trim(),
        essence: essence.trim(),
        accent,
      });
    } else {
      if (!scContext.trim() || !scCommitment.trim()) return;
      await onSaveScenario({
        scenarioId: editingScenario?.id,
        valueId: mode.value.id,
        kind: scKind,
        context: scContext.trim(),
        commitment: scCommitment.trim(),
        practice: scPractice.trim(),
      });
    }
  };

  const title =
    mode.kind === 'create-value'
      ? '新增核心价值'
      : mode.kind === 'edit-value'
        ? `编辑价值 · ${mode.value.keyword}`
        : mode.kind === 'create-scenario'
          ? `新增践行 · ${mode.value.keyword}`
          : `编辑践行 · ${mode.value.keyword}`;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/25 backdrop-blur-xs p-4"
      onClick={onClose}
    >
      <div
        className="w-full max-w-lg rounded-md bg-[#F6F3EC] border border-[#D8D1C4] shadow-xl p-6 text-[#1C1917]"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="flex items-center justify-between pb-4 border-b border-[#E4DDD0]">
          <h2 className="font-editorial text-lg tracking-wider">{title}</h2>
          <button
            type="button"
            onClick={onClose}
            className="p-1 text-[#78716C] hover:text-[#1C1917] cursor-pointer"
            aria-label="关闭"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="mt-5 space-y-4">
          {isValueMode ? (
            <>
              <div className="grid grid-cols-2 gap-4">
                <div>
                  <label className="block text-xs text-[#57534E] mb-1.5">关键词 *</label>
                  <input
                    type="text"
                    value={keyword}
                    onChange={(e) => setKeyword(e.target.value)}
                    placeholder="如：自由、健康、诚实"
                    maxLength={32}
                    required
                    className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F]"
                  />
                </div>
                <div>
                  <label className="block text-xs text-[#57534E] mb-1.5">英文副题</label>
                  <input
                    type="text"
                    value={english}
                    onChange={(e) => setEnglish(e.target.value)}
                    placeholder="如：Autonomy"
                    maxLength={48}
                    className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F]"
                  />
                </div>
              </div>

              <div>
                <label className="block text-xs text-[#57534E] mb-1.5">一句话本质阐述</label>
                <textarea
                  value={essence}
                  onChange={(e) => setEssence(e.target.value)}
                  placeholder="凝练呈现这项价值的核心取向……"
                  rows={3}
                  maxLength={400}
                  className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F] resize-none"
                />
              </div>

              <div>
                <label className="block text-xs text-[#57534E] mb-2">矿物色系</label>
                <div className="flex items-center gap-2.5">
                  {PIGMENT_PRESETS.map((p) => (
                    <button
                      key={p.hex}
                      type="button"
                      onClick={() => setAccent(p.hex)}
                      title={p.label}
                      className={`w-7 h-7 rounded-full border-2 transition-transform cursor-pointer ${
                        accent.toUpperCase() === p.hex ? 'scale-110 border-[#1C1917]' : 'border-transparent'
                      }`}
                      style={{ backgroundColor: p.hex }}
                    />
                  ))}
                </div>
              </div>
            </>
          ) : (
            <>
              <div>
                <label className="block text-xs text-[#57534E] mb-1.5">类型</label>
                <div className="flex gap-2">
                  {(['situation', 'role'] as const).map((k) => (
                    <button
                      key={k}
                      type="button"
                      onClick={() => setScKind(k)}
                      className={`px-3 py-1.5 text-xs rounded border cursor-pointer transition-colors ${
                        scKind === k
                          ? 'bg-[#1C1917] text-[#F6F3EC] border-[#1C1917]'
                          : 'bg-white/60 text-[#57534E] border-[#D8D1C4] hover:border-[#78716C]'
                      }`}
                    >
                      {k === 'situation' ? '情景' : '角色'}
                    </button>
                  ))}
                </div>
              </div>

              <div>
                <label className="block text-xs text-[#57534E] mb-1.5">
                  {scKind === 'situation' ? '触发情景 *' : '所处角色 *'}
                </label>
                <input
                  type="text"
                  value={scContext}
                  onChange={(e) => setScContext(e.target.value)}
                  placeholder={scKind === 'situation' ? '当……时' : '作为……'}
                  maxLength={200}
                  required
                  className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F]"
                />
              </div>

              <div>
                <label className="block text-xs text-[#57534E] mb-1.5">核心践行承诺 *</label>
                <textarea
                  value={scCommitment}
                  onChange={(e) => setScCommitment(e.target.value)}
                  placeholder="在这个情景或角色下，我选择成为怎样的人……"
                  rows={2}
                  maxLength={400}
                  required
                  className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F] resize-none"
                />
              </div>

              <div>
                <label className="block text-xs text-[#57534E] mb-1.5">深入体悟（凝视层展开）</label>
                <textarea
                  value={scPractice}
                  onChange={(e) => setScPractice(e.target.value)}
                  placeholder="更具体的做法或提醒……"
                  rows={3}
                  maxLength={1000}
                  className="w-full px-3 py-2 text-sm bg-white/80 border border-[#D8D1C4] rounded focus:outline-none focus:border-[#2B4C6F] resize-none"
                />
              </div>
            </>
          )}

          <div className="pt-4 border-t border-[#E4DDD0] flex items-center justify-between">
            <div>
              {editingValue && (
                <button
                  type="button"
                  disabled={submitting}
                  onClick={() => void onDeleteValue(editingValue.id)}
                  className="inline-flex items-center gap-1.5 text-xs text-[#9F3A3A] hover:underline cursor-pointer"
                >
                  <Trash2 className="w-3.5 h-3.5" />
                  <span>删除该价值</span>
                </button>
              )}
              {editingScenario && (
                <button
                  type="button"
                  disabled={submitting}
                  onClick={() => void onDeleteScenario(editingScenario.id)}
                  className="inline-flex items-center gap-1.5 text-xs text-[#9F3A3A] hover:underline cursor-pointer"
                >
                  <Trash2 className="w-3.5 h-3.5" />
                  <span>删除该践行</span>
                </button>
              )}
            </div>

            <div className="flex items-center gap-2.5">
              <button
                type="button"
                onClick={onClose}
                className="px-3.5 py-1.5 text-xs text-[#57534E] hover:text-[#1C1917] cursor-pointer"
              >
                取消
              </button>
              <button
                type="submit"
                disabled={submitting}
                className="px-4 py-1.5 text-xs rounded bg-[#1C1917] text-[#F6F3EC] hover:bg-[#292524] disabled:opacity-40 cursor-pointer"
              >
                {submitting ? '保存中…' : '保存'}
              </button>
            </div>
          </div>
        </form>
      </div>
    </div>
  );
};
