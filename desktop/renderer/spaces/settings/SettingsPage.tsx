import React, { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { RefreshCw } from 'lucide-react';
import { useReconcileAllDiaryMirror } from '@renderer/features/diary';
import { backendAdapter } from '@renderer/platform/backendAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import type { PageComponentProps } from '@renderer/shared/navigation';

export const SettingsPage: React.FC<PageComponentProps<'settings.home'>> = () => {
  const status = useBackendStatusStore((s) => s.status);
  const reconcileMutation = useReconcileAllDiaryMirror();
  const [reconcileSummary, setReconcileSummary] = useState<string | null>(null);
  const [restarting, setRestarting] = useState(false);

  const healthQuery = useQuery({
    queryKey: ['backend', 'health', status.connectionGen],
    queryFn: () => backendAdapter.getHealth(),
    enabled: status.state === 'ready',
  });

  const handleFullReconcile = async () => {
    setReconcileSummary(null);
    try {
      const res = await reconcileMutation.mutateAsync(false);
      const actionCount = Object.keys(res.actions).length;
      const errorCount = Object.keys(res.errors).length;
      setReconcileSummary(`核对完成：处理 ${actionCount} 个日期，错误 ${errorCount} 项`);
      void healthQuery.refetch();
    } catch (err) {
      setReconcileSummary(err instanceof Error ? err.message : '镜像核对失败');
    }
  };

  const handleRestartBackend = async () => {
    setRestarting(true);
    try {
      await backendAdapter.restart();
    } finally {
      setRestarting(false);
    }
  };

  const health = healthQuery.data;

  return (
    <div className="h-full w-full overflow-y-auto bg-[#F8FAFC] text-[#172437] p-8 sm:p-12">
      <div className="max-w-3xl mx-auto space-y-6">
        <header>
          <div className="text-xs uppercase tracking-[0.2em] text-[#526176]">Settings · 系统与诊断</div>
          <h1 className="text-2xl font-semibold mt-1">本地服务与镜像状态</h1>
        </header>

        <section className="rounded-xl border border-[#DCE3EC] bg-white p-5 space-y-4">
          <div className="flex items-center justify-between">
            <h2 className="text-sm font-semibold">Python 本地后端</h2>
            <span className="text-xs px-2.5 py-1 rounded-full bg-[#EEF2F7] font-mono">
              {status.state} · gen #{status.connectionGen}
            </span>
          </div>

          <dl className="grid grid-cols-1 sm:grid-cols-2 gap-3 text-xs">
            <div className="rounded-lg bg-[#F8FAFC] p-3 border border-[#E6ECF3]">
              <dt className="text-[#526176]">当前实例 ID</dt>
              <dd className="font-mono mt-1 break-all">{status.instanceId ?? '—'}</dd>
            </div>
            <div className="rounded-lg bg-[#F8FAFC] p-3 border border-[#E6ECF3]">
              <dt className="text-[#526176]">当前 Sync Seq</dt>
              <dd className="font-mono mt-1 tabular-nums">
                {health ? health.current_sync_seq : '—'}
              </dd>
            </div>
            <div className="rounded-lg bg-[#F8FAFC] p-3 border border-[#E6ECF3]">
              <dt className="text-[#526176]">Windows .md 镜像状态</dt>
              <dd className="mt-1">
                {health
                  ? health.mirror_enabled
                    ? `已启用（待重试 ${health.mirror_pending_count} · 需人工核对 ${health.mirror_review_count}）`
                    : '未启用'
                  : '—'}
              </dd>
            </div>
            <div className="rounded-lg bg-[#F8FAFC] p-3 border border-[#E6ECF3]">
              <dt className="text-[#526176]">已注册同步表</dt>
              <dd className="font-mono mt-1">
                {health ? health.registered_tables.join(', ') : '—'}
              </dd>
            </div>
          </dl>

          {status.errorDetail && (
            <div className="text-xs text-[#9E4732] bg-[#FAF0ED] border border-[#E5C2B8] rounded-lg px-3.5 py-2.5">
              {status.errorCode}: {status.errorDetail}
            </div>
          )}

          <div className="flex flex-wrap items-center gap-2.5 pt-1">
            <button
              type="button"
              disabled={status.state !== 'ready' || reconcileMutation.isPending}
              onClick={() => void handleFullReconcile()}
              className="inline-flex items-center gap-1.5 text-xs px-3.5 py-2 rounded-lg bg-[#2056A8] text-white hover:bg-[#19458A] cursor-pointer disabled:opacity-40"
            >
              <RefreshCw className={`w-3.5 h-3.5 ${reconcileMutation.isPending ? 'animate-spin' : ''}`} />
              <span>手动核对全部日记 .md 目录</span>
            </button>
            <button
              type="button"
              disabled={restarting}
              onClick={() => void handleRestartBackend()}
              className="text-xs px-3.5 py-2 rounded-lg border border-[#DCE3EC] bg-white hover:bg-[#F1F5F9] cursor-pointer disabled:opacity-40"
            >
              {restarting ? '重启中…' : '重启本地后端'}
            </button>
          </div>

          {reconcileSummary && <p className="text-xs text-[#2D6A4F]">{reconcileSummary}</p>}
        </section>
      </div>
    </div>
  );
};

export default SettingsPage;
