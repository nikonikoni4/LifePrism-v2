import React, { useCallback, useEffect, useRef, useState } from 'react';
import { ExpandableText } from '@renderer/shared/ui/ExpandableText';
import {
  Archive,
  ArrowRight,
  Compass,
  Droplets,
  Edit2,
  Mountain,
  PenTool,
  RotateCcw,
  Trash2,
  Wind,
  X,
} from 'lucide-react';
import type { CommitmentDto, CommitmentStatus } from '@bridge/types';
import { valuesApi } from '@renderer/features/values';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import type { PageComponentProps } from '@renderer/shared/navigation';
import { commitmentsApi } from './api';

function scrollToCommitment(node: HTMLDivElement | null) {
  node?.scrollIntoView?.({ block: 'center' });
}

export const CommitmentsPage: React.FC<PageComponentProps<'mindspace.commitments'>> = ({ nav, params }) => {
  const backendStatus = useBackendStatusStore((s) => s.status);
  const [commitments, setCommitments] = useState<CommitmentDto[]>([]);
  const [valueOptions, setValueOptions] = useState<string[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);

  const [isAdding, setIsAdding] = useState(false);
  const [editingId, setEditingId] = useState<string | null>(null);
  const [formValueLabel, setFormValueLabel] = useState('');
  const [formAction, setFormAction] = useState('');

  const revision = useBackendStatusStore((s) => (s.revisions.values ?? 0) + (s.revisions.commitments ?? 0));
  const version = `${backendStatus.connectionGen}:${backendStatus.instanceId}:${revision}`;
  const latest = useRef<{ version: string } | null>(null);
  const fetchData = useCallback(async () => {
    const request = { version };
    latest.current = request;
    try {
      const [cmtRes, universe] = await Promise.all([
        commitmentsApi.list(),
        valuesApi.getUniverse(),
      ]);
      if (latest.current !== request) return;
      setCommitments(cmtRes.items);
      setValueOptions(universe.values.map((v) => v.keyword));
      setError(null);
    } catch (e) {
      if (latest.current !== request) return;
      setError(e instanceof Error ? e.message : '数据加载失败');
    } finally {
      if (latest.current === request) setLoading(false);
    }
  }, [version]);

  const editing = Boolean(editingId || isAdding || submitting);
  useEffect(() => {
    if (backendStatus.state !== 'ready') latest.current = null;
    else if (!editing && latest.current?.version !== version) void fetchData();
  }, [backendStatus.state, fetchData, version, editing]);

  useEffect(() => {
    if (!error) return;
    const t = setTimeout(() => setError(null), 3000);
    return () => clearTimeout(t);
  }, [error]);

  const resetForm = () => {
    setIsAdding(false);
    setEditingId(null);
    setFormValueLabel('');
    setFormAction('');
  };

  const handleAdd = async () => {
    if (!formAction.trim() || submitting) return;
    setSubmitting(true);
    try {
      await commitmentsApi.create({
        content: formAction.trim(),
        value_label: formValueLabel.trim(),
        connectionGen: backendStatus.connectionGen,
        expectedInstanceId: backendStatus.instanceId ?? undefined,
      });
      resetForm();
      await fetchData();
    } catch (e) {
      setError(e instanceof Error ? e.message : '创建失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleUpdate = async () => {
    if (!editingId || !formAction.trim() || submitting) return;
    const original = commitments.find((c) => c.id === editingId);
    if (!original) return;

    const trimmedContent = formAction.trim();
    const trimmedLabel = formValueLabel.trim();
    if (trimmedContent === original.content && trimmedLabel === original.value_label) {
      resetForm();
      return;
    }

    setSubmitting(true);
    try {
      await commitmentsApi.update({
        commitmentId: editingId,
        content: trimmedContent,
        value_label: trimmedLabel,
        connectionGen: backendStatus.connectionGen,
        expectedInstanceId: backendStatus.instanceId ?? undefined,
      });
      resetForm();
      await fetchData();
    } catch (e) {
      setError(e instanceof Error ? e.message : '更新失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleDelete = async (id: string, e: React.MouseEvent) => {
    e.stopPropagation();
    if (submitting) return;
    if (!window.confirm('确定要放下这条承诺吗？')) return;

    setSubmitting(true);
    try {
      await commitmentsApi.delete(
        id,
        backendStatus.connectionGen,
        backendStatus.instanceId ?? undefined,
      );
      await fetchData();
    } catch (err) {
      setError(err instanceof Error ? err.message : '删除失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleToggleComplete = async (id: string) => {
    if (submitting) return;
    const item = commitments.find((c) => c.id === id);
    if (!item || item.status === 'archived') return;
    const newStatus: CommitmentStatus = item.status === 'completed' ? 'active' : 'completed';
    setSubmitting(true);
    try {
      await commitmentsApi.update({
        commitmentId: id,
        status: newStatus,
        connectionGen: backendStatus.connectionGen,
        expectedInstanceId: backendStatus.instanceId ?? undefined,
      });
      await fetchData();
    } catch (err) {
      setError(err instanceof Error ? err.message : '状态切换失败');
    } finally {
      setSubmitting(false);
    }
  };

  const handleToggleArchive = async (id: string, e: React.MouseEvent) => {
    e.stopPropagation();
    if (submitting) return;
    const item = commitments.find((c) => c.id === id);
    if (!item || item.status === 'completed') return;
    const newStatus: CommitmentStatus = item.status === 'archived' ? 'active' : 'archived';
    setSubmitting(true);
    try {
      await commitmentsApi.update({
        commitmentId: id,
        status: newStatus,
        connectionGen: backendStatus.connectionGen,
        expectedInstanceId: backendStatus.instanceId ?? undefined,
      });
      await fetchData();
    } catch (err) {
      setError(err instanceof Error ? err.message : '搁置切换失败');
    } finally {
      setSubmitting(false);
    }
  };

  const startEdit = (c: CommitmentDto, e: React.MouseEvent) => {
    e.stopPropagation();
    setEditingId(c.id);
    setFormValueLabel(c.value_label);
    setFormAction(c.content);
    setIsAdding(true);
  };

  const formatDate = (iso: string) => {
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso.slice(0, 10);
    return `${d.getMonth() + 1}月${d.getDate()}日`;
  };

  const splitValue = (val: string) => {
    const label = val.trim() || '承诺';
    return {
      core: label.slice(0, 2),
      extended: label.length > 2 ? label.slice(2) : null,
    };
  };

  if (loading) {
    return (
      <div
        data-testid="commitments-page"
        className="w-full h-full bg-[#F2F4F1] flex items-center justify-center"
      >
        <p className="font-editorial text-lg text-[#6B7875] tracking-widest animate-pulse">
          观想中…
        </p>
      </div>
    );
  }

  return (
    <div
      data-testid="commitments-page"
      className="relative w-full h-full overflow-y-auto overflow-x-hidden bg-[#F2F4F1] text-[#2C3835] selection:bg-[#A64B4B] selection:text-white"
    >
      {/* Error Toast */}
      {error && (
        <div className="fixed top-6 left-1/2 -translate-x-1/2 z-[200] px-6 py-3 bg-[#A64B4B] text-white rounded shadow-lg font-editorial text-sm tracking-wide">
          {error}
        </div>
      )}

      {/* Exit Button */}
      <button
        type="button"
        onClick={nav.canGoBack ? nav.goBack : () => nav.selectSpace('mindspace')}
        className="fixed top-6 right-6 z-40 p-2 rounded-full bg-[#2C3835]/5 hover:bg-[#2C3835]/10 text-[#2C3835] transition-colors cursor-pointer"
        title={'返回' + (nav.backLabel ?? '心灵空间')}
        aria-label={'返回' + (nav.backLabel ?? '心灵空间')}
      >
        <X size={22} />
      </button>

      <div className="fixed inset-0 pointer-events-none z-0 bg-gradient-to-br from-[#F8FAF9] to-[#E6E8E5]" />

      {/* Main Layout */}
      <div className="relative z-10 flex min-h-full">
        {/* Left Pillar */}
        <aside className="hidden md:flex w-32 lg:w-40 flex-col items-center py-12 border-r border-[#2C3835]/10 sticky top-0 h-screen bg-[#F2F4F1]/40 shrink-0">
          <div className="flex-1 flex flex-col items-center justify-center space-y-12">
            <div className="writing-vertical-rl font-editorial font-bold text-3xl tracking-[0.5em] text-[#2C3835] opacity-90">
              接纳承诺
            </div>
            <div className="w-[1px] h-24 bg-[#2C3835]/20" />
            <div className="writing-vertical-rl font-editorial text-sm tracking-[0.3em] text-[#6B7875]">
              观想 · 觉察 · 行动
            </div>
          </div>
          <div className="mt-auto pb-8">
            <div className="w-8 h-8 rounded-full border border-[#2C3835] flex items-center justify-center opacity-40">
              <span className="font-serif text-xs">{commitments.length}</span>
            </div>
          </div>
        </aside>

        {/* Content */}
        <main className="flex-1 min-h-full">
          <div className="max-w-5xl mx-auto px-6 py-12 md:py-24">
            <header className="md:hidden mb-16 text-center">
              <h1 className="font-editorial text-4xl text-[#2C3835] mb-4">接纳承诺</h1>
              <p className="font-editorial text-xs tracking-widest text-[#6B7875]">
                叶随流水意，心随承诺行
              </p>
            </header>

            <section className="mb-20 md:pl-12 opacity-80">
              <div className="flex gap-4 text-[#3A4A45] mb-6">
                <Wind size={20} strokeWidth={1} />
                <Droplets size={20} strokeWidth={1} />
                <Mountain size={20} strokeWidth={1} />
              </div>
              <p className="font-editorial text-lg md:text-xl leading-loose max-w-2xl text-[#3A4A45]">
                想象你的思绪如同溪流落叶。与其试图阻挡水流，不如观察它们缓缓飘过。
                <br />
                在这静谧之处，种下你的承诺。
              </p>
            </section>

            {/* Card List */}
            <div className="space-y-12 md:pl-8 pb-32">
              {commitments.map((item) => {
                const { core, extended } = splitValue(item.value_label);
                const isCompleted = item.status === 'completed';
                const isArchived = item.status === 'archived';

                return (
                  <div
                    key={item.id}
                    ref={item.id === params.commitmentId ? scrollToCommitment : undefined}
                    style={item.id === params.commitmentId ? { background: '#4A635D0D', borderRadius: 16 } : undefined}
                    onClick={() => void handleToggleComplete(item.id)}
                    className={`group relative pl-8 md:pl-12 py-2 transition-all duration-500 ease-out ${
                      isArchived ? 'opacity-40 cursor-default' : 'cursor-pointer'
                    } ${isCompleted ? 'opacity-60 grayscale-[0.8]' : ''}`}
                  >
                    <div className="absolute left-0 top-0 bottom-0 w-[1px] bg-[#2C3835]/10 group-hover:bg-[#2C3835]/30 transition-colors duration-500" />
                    <div
                      className={`absolute left-[-5px] top-8 w-[11px] h-[11px] rounded-full border border-[#F2F4F1] shadow-sm transition-all duration-500 z-10 ${
                        isCompleted
                          ? 'bg-[#A64B4B] scale-75'
                          : isArchived
                            ? 'bg-[#BCC5C1] scale-75'
                            : 'bg-[#4A635D] group-hover:scale-125'
                      }`}
                    />

                    {/* Card Body */}
                    <div
                      className={`relative p-8 md:p-10 rounded-sm transition-all duration-500 ${
                        isArchived
                          ? 'bg-transparent border border-dashed border-[#2C3835]/20'
                          : isCompleted
                            ? 'bg-transparent translate-x-4'
                            : 'bg-[#3A4A45] text-[#F2F4F1] hover:-translate-y-1 shadow-sm hover:shadow-lg'
                      }`}
                    >
                      <div className="flex flex-col md:flex-row gap-6 md:gap-10 items-start">
                        {/* Left: Core Value */}
                        <div className="md:w-12 flex-shrink-0 pt-1">
                          <div
                            className={`font-editorial font-bold text-xl md:text-2xl tracking-widest md:writing-vertical-rl ${
                              isArchived
                                ? 'text-[#2C3835]/40 italic'
                                : isCompleted
                                  ? 'text-[#2C3835]'
                                  : 'text-[#A3B0AC]'
                            }`}
                          >
                            {core}
                          </div>
                          {extended && (
                            <div className="mt-2 w-1 h-1 rounded-full bg-[#A64B4B] mx-auto opacity-60 md:block hidden" />
                          )}
                        </div>

                        {/* Right: Content */}
                        <div className="flex-1 space-y-4">
                          {extended && (
                            <div
                              className={`inline-block mb-2 px-3 py-1 rounded-full text-xs font-editorial tracking-widest ${
                                isCompleted
                                  ? 'bg-[#2C3835]/5 text-[#2C3835]/40'
                                  : isArchived
                                    ? 'bg-[#2C3835]/5 text-[#2C3835]/30'
                                    : 'bg-[#F2F4F1]/10 text-[#A3B0AC]'
                              }`}
                            >
                              延续 · {extended}
                            </div>
                          )}
                          <p
                            className={`font-editorial text-lg md:text-xl leading-relaxed tracking-wide transition-all duration-500 ${
                              isArchived
                                ? 'text-[#6B7875]/60 italic'
                                : isCompleted
                                  ? 'text-[#6B7875] line-through decoration-[#A64B4B]/30'
                                  : 'text-[#F0F2EF] font-light'
                            }`}
                          >
                            {item.content}
                          </p>

                          <div
                            className={`flex justify-between items-center pt-4 border-t ${
                              isCompleted || isArchived
                                ? 'border-[#2C3835]/10'
                                : 'border-[#F2F4F1]/10'
                            }`}
                          >
                            <span
                              className={`text-xs tracking-widest font-editorial ${
                                isCompleted ? 'text-[#A64B4B]' : 'text-[#8F9E99]'
                              }`}
                            >
                              {formatDate(item.created_at)}
                            </span>

                            <div
                              className={`flex gap-4 ${
                                isCompleted ? 'opacity-0' : 'opacity-0 group-hover:opacity-100'
                              } transition-opacity duration-300`}
                            >
                              {!isCompleted && !isArchived && (
                                <button
                                  type="button"
                                  onClick={(e) => startEdit(item, e)}
                                  className="text-[#8F9E99] hover:text-white transition-colors cursor-pointer"
                                  title="修习"
                                >
                                  <Edit2 size={14} />
                                </button>
                              )}
                              {!isCompleted && (
                                <button
                                  type="button"
                                  onClick={(e) => void handleToggleArchive(item.id, e)}
                                  className="text-[#8F9E99] hover:text-[#BCC5C1] transition-colors cursor-pointer"
                                  title={isArchived ? '恢复' : '搁置'}
                                >
                                  {isArchived ? <RotateCcw size={14} /> : <Archive size={14} />}
                                </button>
                              )}
                              <button
                                type="button"
                                onClick={(e) => {
                                  e.stopPropagation();
                                  nav.pushTarget({ targetId: 'mindspace.values', params: {} });
                                }}
                                className="text-[#8F9E99] hover:text-[#F2F4F1] transition-colors cursor-pointer"
                                title="前往价值场"
                              >
                                <Compass size={14} />
                              </button>
                              <button
                                type="button"
                                onClick={(e) => void handleDelete(item.id, e)}
                                className="text-[#8F9E99] hover:text-[#FF9999] transition-colors cursor-pointer"
                                title="放下"
                              >
                                <Trash2 size={14} />
                              </button>
                            </div>
                          </div>
                        </div>

                        {/* Stamp */}
                        {isCompleted && (
                          <div className="absolute top-6 right-8 md:top-8 md:right-10 w-20 h-20 border-2 border-[#A64B4B] flex flex-col items-center justify-center pointer-events-none opacity-80 rotate-[-15deg]">
                            <span className="font-editorial font-bold text-[#A64B4B] text-2xl leading-none">
                              行
                            </span>
                            <span className="font-editorial font-bold text-[#A64B4B] text-2xl leading-none">
                              动
                            </span>
                          </div>
                        )}
                      </div>
                    </div>
                  </div>
                );
              })}

              {/* Add Box */}
              <div
                onClick={() => setIsAdding(true)}
                className="group relative pl-8 md:pl-12 py-2 cursor-pointer"
              >
                <div className="absolute left-0 top-0 bottom-0 w-[1px] bg-[#2C3835]/10" />
                <div className="absolute left-[-5px] top-8 w-[11px] h-[11px] rounded-full border border-[#2C3835]/20 bg-[#F2F4F1] group-hover:bg-[#4A635D] transition-all duration-300" />
                <div className="relative p-10 md:p-14 border border-dashed border-[#2C3835]/20 rounded-sm bg-[#2C3835]/[0.02] hover:bg-[#2C3835]/[0.05] transition-all duration-300 flex flex-col items-center justify-center space-y-4">
                  <PenTool
                    size={28}
                    strokeWidth={1}
                    className="text-[#2C3835]/30 group-hover:text-[#2C3835]/60 transition-all mb-2"
                  />
                  <div className="font-editorial text-3xl text-[#2C3835]/40 group-hover:text-[#2C3835]/80 transition-colors">
                    起愿 · 落笔
                  </div>
                  <p className="font-editorial text-sm tracking-[0.3em] text-[#6B7875]/40 group-hover:text-[#6B7875]/80">
                    在此刻，种下新的承诺
                  </p>
                </div>
              </div>
            </div>
          </div>
        </main>
      </div>

      {/* Slide-in Form */}
      <div
        className={`fixed inset-0 z-50 flex justify-end transition-opacity duration-300 ${
          isAdding ? 'opacity-100 pointer-events-auto' : 'opacity-0 pointer-events-none delay-100'
        }`}
      >
        <div className="absolute inset-0 bg-[#2C3835]/40" onClick={resetForm} />
        <div
          className={`relative w-full md:w-[600px] h-full bg-[#F2F4F1] shadow-[-20px_0_60px_rgba(0,0,0,0.2)] flex flex-col transform transition-transform duration-500 ${
            isAdding ? 'translate-x-0' : 'translate-x-full'
          }`}
        >
          <div className="relative z-10 p-12 h-full overflow-y-auto flex flex-col">
            <div className="flex justify-between items-center mb-12">
              <h2 className="font-editorial text-3xl text-[#2C3835]">
                {editingId ? '修习' : '起愿'}
              </h2>
              <button
                type="button"
                onClick={resetForm}
                className="p-2 hover:bg-[#2C3835]/5 rounded-full transition-colors cursor-pointer"
                aria-label="关闭"
              >
                <X size={24} className="text-[#6B7875]" />
              </button>
            </div>
            <div className="space-y-12 flex-1">
              <div className="group">
                <label className="block font-editorial text-[#A64B4B] text-sm tracking-widest mb-4 opacity-70">
                  价值 · VALUE（可选）
                </label>
                <input
                  type="text"
                  value={formValueLabel}
                  onChange={(e) => setFormValueLabel(e.target.value)}
                  placeholder="输入或点选下方核心价值…"
                  maxLength={120}
                  className="w-full bg-transparent border-b border-[#2C3835]/20 py-3 font-editorial font-bold text-2xl text-[#2C3835] placeholder-[#BCC5C1] focus:outline-none focus:border-[#2C3835]"
                />
                {valueOptions.length > 0 && (
                  <div className="flex flex-wrap gap-2 mt-4">
                    {valueOptions.map((kw) => (
                      <button
                        key={kw}
                        type="button"
                        onClick={() => setFormValueLabel(kw)}
                        className={`px-3 py-1 rounded-full text-xs font-editorial tracking-wider border transition-colors cursor-pointer ${
                          formValueLabel === kw
                            ? 'bg-[#2C3835] text-[#F2F4F1] border-[#2C3835]'
                            : 'bg-transparent text-[#576561] border-[#2C3835]/20 hover:border-[#2C3835]'
                        }`}
                      >
                        {kw}
                      </button>
                    ))}
                  </div>
                )}
              </div>
              <div className="group">
                <ExpandableText
                  title="承诺"
                  label="行动"
                  caption={
                    <span className="font-editorial text-[#A64B4B] text-sm tracking-widest opacity-70">
                      行动 · ACTION
                    </span>
                  }
                  value={formAction}
                  onChange={setFormAction}
                  rows={4}
                  maxLength={500}
                  className="w-full bg-transparent border-b border-[#2C3835]/20 py-4 font-editorial text-xl text-[#3A4A45] placeholder-[#BCC5C1] focus:outline-none focus:border-[#2C3835] resize-none leading-loose"
                  placeholder="此刻，我承诺…"
                />
              </div>
            </div>
            <div className="mt-auto flex justify-end">
              <button
                type="button"
                onClick={() => void (editingId ? handleUpdate() : handleAdd())}
                disabled={!formAction.trim() || submitting}
                className="group relative px-10 py-4 bg-[#2C3835] text-[#F2F4F1] overflow-hidden disabled:opacity-40 disabled:cursor-not-allowed cursor-pointer"
              >
                <div className="absolute inset-0 w-0 bg-[#4A635D] transition-all duration-[250ms] group-hover:w-full" />
                <span className="relative font-editorial tracking-[0.2em] flex items-center gap-4">
                  {submitting ? '落笔中…' : editingId ? '更正' : '落笔'} <ArrowRight size={16} />
                </span>
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
};

export default CommitmentsPage;
