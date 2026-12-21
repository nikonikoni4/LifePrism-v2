import { useCallback, useEffect, useRef, useState } from 'react';
import type { ChatPage, Send, Turn } from '@bridge/chat';
import { useQueryClient } from '@tanstack/react-query';
import { recordToolLabels } from '@renderer/shared/recordToolLabels';
import { chatAdapter } from '@renderer/platform/chatAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

function merge(previous: Turn[], updates: Turn[]) {
  const map = new Map(previous.map((item) => [item.seq, item]));
  for (const turn of updates) map.set(turn.seq, turn);
  return [...map.values()].sort((a, b) => a.seq - b.seq);
}

function describe(error: unknown) {
  const detail = error instanceof Error ? error.message.split('Error: ').at(-1) : null;
  return detail && /^[\u4e00-\u9fff]/u.test(detail) && detail.length < 100
    ? detail : '无法连接聊天服务，请刷新后再试';
}

export function useConversation(open: boolean, session: string) {
  const client = useQueryClient();
  const [tool, setTool] = useState('');
  const revalidate = useCallback((turn: Turn) => {
    const keys = new Set<string>();
    for (const action of turn.actions ?? []) {
      if (action.status !== 'saved') continue;
      for (const t of action.targets) keys.add(t.source === 'custom' ? 'records' : t.source);
    }
    for (const key of keys) void client.invalidateQueries({ queryKey: [key] });
  }, [client]);
  const { state, connectionGen: generation, instanceId } = useBackendStatusStore((s) => s.status);
  const ready = state === 'ready' && !!instanceId;
  const [page, setPage] = useState<ChatPage | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [loadingEarlier, setLoadingEarlier] = useState(false);
  const [partial, setPartial] = useState('');
  const active = useRef<string | null>(null);
  const pendingRefresh = useRef(false);
  const request = useRef(0);
  const last = page?.turns.at(-1);
  const running = last?.state === 'running' ? last : null;

  const refresh = useCallback(async () => {
    if (!instanceId || !ready || active.current) return;
    const ticket = ++request.current;
    try {
      const next = await chatAdapter.history({ kind: 'history', session_id: session, generation, instance_id: instanceId });
      if (ticket !== request.current) return;
      setPage((prev) => {
        if (!prev?.turns.length || prev.instance_id !== next.instance_id ||
            prev.session_generation !== next.session_generation || !next.has_more) return next;
        const earlier = prev.turns[0]!.seq < (next.turns[0]?.seq ?? 0);
        return earlier ? { ...next, has_more: prev.has_more, turns: merge(prev.turns, next.turns) } : next;
      });
      setError('');
      return next;
    } catch (e) {
      if (ticket === request.current) {
        setError(describe(e));
        if (session !== 'default' && describe(e).includes('会话已删除')) setPage(null);
      }
    }
  }, [ready, session, instanceId, generation]);

  useEffect(() => {
    setPage(null);
    setError('');
    setLoadingEarlier(false);
  }, [session]);

  useEffect(() => {
    if (!open) return;
    const reload = () => {
      if (active.current) pendingRefresh.current = true;
      else void refresh();
    };
    reload();
    window.addEventListener('focus', reload);
    const poll = window.setInterval(() => {
      if (!document.hidden && !active.current) void refresh();
    }, 15000);
    window.addEventListener('lifeprism-models-saved', reload);
    return () => {
      window.removeEventListener('focus', reload);
      window.clearInterval(poll);
      window.removeEventListener('lifeprism-models-saved', reload);
      pendingRefresh.current = false;
      request.current++;
    };
  }, [open, refresh]);

  useEffect(() => {
    if (busy || !pendingRefresh.current) return;
    pendingRefresh.current = false;
    void refresh();
  }, [busy, refresh]);

  // A window can reattach while another client or a disconnected stream is still generating.
  useEffect(() => {
    if (!open || !running || busy) return;
    const timer = window.setInterval(() => void refresh(), 1500);
    return () => window.clearInterval(timer);
  }, [open, running, busy, refresh]);

  async function earlier() {
    const first = page?.turns[0];
    if (!instanceId || !ready || !first || loadingEarlier || !page.has_more) return;
    const ticket = request.current;
    setLoadingEarlier(true);
    try {
      const next = await chatAdapter.history({ kind: 'history', session_id: session, generation, instance_id: instanceId, before: first.seq });
      if (ticket !== request.current) return;
      if (next.session_generation !== page.session_generation) {
        await refresh();
        return;
      }
      setPage((prev) => prev && prev.session_generation === next.session_generation
        ? { ...prev, has_more: next.has_more, turns: merge(next.turns, prev.turns) } : prev);
    } catch (e) {
      setError(describe(e));
    } finally {
      setLoadingEarlier(false);
    }
  }

  const update = (turn: Turn) => setPage((prev) => prev && ({ ...prev, turns: merge(prev.turns, [turn]) }));

  const decide = useCallback(async (run_id: string, action_id: string, approve: boolean) => {
    if (!instanceId || !ready) throw new Error('本地服务未连接');
    const turn = await chatAdapter.decision({ kind: 'decision', session_id: session, run_id, action_id, approve, generation, instance_id: instanceId });
    setPage((prev) => prev && prev.instance_id === instanceId
      ? { ...prev, turns: prev.turns.map((t) => t.run_id === turn.run_id ? turn : t) }
      : prev);
    revalidate(turn);
  }, [instanceId, generation, session, ready, revalidate]);

  async function send(question: string, reference: string | null, retry: Turn | undefined, accepted: () => void, images?: string[]) {
    if (!page?.target || !ready || !instanceId || active.current || running) return;
    const cmd: Send = {
      kind: 'send', session_id: session, images, generation, instance_id: instanceId, revision: page.revision,
      run_id: crypto.randomUUID(), question, reference, retry_of: retry?.run_id ?? null,
    };
    active.current = cmd.run_id;
    request.current++;
    setBusy(true);
    setError('');
    setPartial('');
    let acknowledged = false;
    try {
      const result = await chatAdapter.send(cmd, (progress) => {
        if (active.current !== cmd.run_id) return;
        if ('started' in progress) {
          acknowledged = true;
          update(progress.started);
          accepted();
        } else if ('tool' in progress) {
          setTool(recordToolLabels[progress.tool] ?? '处理记录');
        } else {
          setTool('');
          setPartial((value) => value + progress.delta);
        }
      });
      update(result);
      revalidate(result);
      if (!acknowledged) accepted();
      return result;
    } catch (e) {
      active.current = null;
      const snapshot = await refresh();
      const known = snapshot?.turns.find((msg) => msg.run_id === cmd.run_id);
      if (known) {
        revalidate(known);
        if (!acknowledged) accepted();
        return known;
      } else setError(describe(e));
    } finally {
      active.current = null;
      setPartial('');
      setTool('');
      setBusy(false);
    }
  }

  async function stop() {
    if (!instanceId || !running) return;
    try {
      const turn = await chatAdapter.stop({ kind: 'stop', session_id: session, generation, instance_id: instanceId, run_id: running.run_id });
      update(turn);
      revalidate(turn);
    } catch (e) {
      setError(describe(e));
    }
  }

  return { page, generation, ready, error, busy, running, partial: tool ? '正在' + tool + '…' : partial,
    send, stop, refresh, earlier, loadingEarlier, decide };
}
