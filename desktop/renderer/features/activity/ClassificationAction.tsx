import { useEffect, useRef, useState } from 'react';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { Loader2, Tags, X } from 'lucide-react';
import type { PageNavContext } from '@renderer/shared/navigation';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { message } from './data';

export function useClassification(nav: PageNavContext) {
  const client = useQueryClient();
  const backend = useBackendStatusStore((s) => s.status);
  const ready = backend.state === 'ready';
  const key = ['settings', 'classification', backend.connectionGen];
  const shell = useQuery({
    queryKey: ['settings', 'shell', backend.connectionGen],
    queryFn: () => requestSettings({ kind: 'shell' }),
    enabled: ready,
    retry: false,
  });
  const query = useQuery({
    queryKey: key,
    queryFn: () => requestSettings({ kind: 'classification' }),
    enabled: ready,
    retry: false,
    refetchInterval: (q) => (q.state.data?.running ? 900 : 5000),
  });
  const state = query.data;
  const last = useRef<string | null | undefined>(undefined);
  const [result, show] = useState<{
    text: string;
    error?: string | null;
    id?: string | null;
    settings?: boolean;
  } | null>(null);
  const run = useMutation({
    mutationFn: async () => {
      await client.cancelQueries({ queryKey: key });
      return requestSettings({ kind: 'retryClassification' });
    },
    onSuccess: (data) => client.setQueryData(key, data),
    onError: (err) => show({ text: message(err) ?? '请求失败', settings: true }),
  });
  useEffect(() => {
    if (!state) return;
    const previous = last.current;
    last.current = state.last_run;
    if (previous === undefined || previous === state.last_run || !state.last_run) return;
    void client.invalidateQueries({ queryKey: ['activity'] });
    show({
      text: state.last_result ?? '分类完成',
      error: state.error ?? state.monitor_error,
      id: state.monitor_error ? null : state.last_run,
    });
  }, [client, state]);
  useEffect(() => {
    if (!result) return;
    const timer = setTimeout(() => show(null), result.error ? 15000 : 7000);
    return () => clearTimeout(timer);
  }, [result]);
  const busy = run.isPending || state?.running;
  const action = (
    <button
      type="button"
      disabled={busy || (!state && !query.error)}
      onClick={() => {
        if (!state) {
          void query.refetch();
          show({ text: '暂时无法读取分类状态，请稍后重试' });
          return;
        }
        if (!state.config.enabled) {
          show({
            text: '请先在活动采集中开启窗口自动分类，并确认允许发送应用名和窗口标题。',
            settings: true,
          });
          return;
        }
        show(null);
        run.mutate();
      }}
      title="处理本机所有日期符合条件的未分类活动，包括此前失败的记录。未命中缓存时可能产生模型费用。"
      className="flex items-center justify-center gap-2 px-4 py-2.5 rounded-xl text-white text-sm font-semibold bg-[#5B8FF9] hover:bg-[#4a7ee7] disabled:opacity-65 transition-colors shadow-sm whitespace-nowrap"
    >
      {busy ? <Loader2 size={16} className="animate-spin" /> : <Tags size={16} />}
      {busy ? '分类中…' : '立即分类'}
    </button>
  );
  const notice = result && (
    <div
      role="status"
      className="absolute top-4 left-1/2 -translate-x-1/2 z-50 flex gap-3 items-center w-max max-w-[94%] bg-white text-sm text-slate-700 px-4 py-3 border border-slate-200 rounded-xl shadow-lg"
    >
      <div>
        {result.text}
        {result.error && <p className="text-amber-700">{result.error}</p>}
      </div>
      {result.settings && (
        <button
          className="text-blue-600 whitespace-nowrap"
          onClick={() =>
            nav.pushTarget({ targetId: 'settings.home', params: { activitySettings: true } })
          }
        >
          前往设置
        </button>
      )}
      {result.id && shell.data?.developer && (
        <button
          className="text-blue-600 whitespace-nowrap"
          onClick={() =>
            nav.pushTarget({ targetId: 'settings.home', params: { classificationRun: result.id! } })
          }
        >
          查看详情
        </button>
      )}
      <button aria-label="关闭分类提示" onClick={() => show(null)}>
        <X size={15} />
      </button>
    </div>
  );
  return { action, notice };
}
