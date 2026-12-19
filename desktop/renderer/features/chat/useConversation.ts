import { useCallback, useEffect, useRef, useState } from 'react';
import type { ChatPage, Send, Turn } from '@bridge/chat';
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

export function useConversation(open: boolean) {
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
      const next = await chatAdapter.history({ kind: 'history', generation, instance_id: instanceId });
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
      if (ticket === request.current) setError(describe(e));
    }
  }, [ready, instanceId, generation]);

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
    setLoadingEarlier(true);
    try {
      const next = await chatAdapter.history({ kind: 'history', generation, instance_id: instanceId, before: first.seq });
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

  async function send(question: string, reference: string | null, retry: Turn | undefined, accepted: () => void) {
    if (!page?.target || !ready || !instanceId || active.current || running) return;
    const cmd: Send = {
      kind: 'send', generation, instance_id: instanceId, revision: page.revision,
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
        } else setPartial((value) => value + progress.delta);
      });
      update(result);
      if (!acknowledged) accepted();
    } catch (e) {
      active.current = null;
      const snapshot = await refresh();
      if (snapshot?.turns.some((msg) => msg.run_id === cmd.run_id)) {
        if (!acknowledged) accepted();
      } else setError(describe(e));
    } finally {
      active.current = null;
      setPartial('');
      setBusy(false);
    }
  }

  async function stop() {
    if (!instanceId || !running) return;
    try {
      update(await chatAdapter.stop({ kind: 'stop', generation, instance_id: instanceId, run_id: running.run_id }));
    } catch (e) {
      setError(describe(e));
    }
  }

  return { page, ready, error, busy, running, partial, send, stop, refresh, earlier, loadingEarlier };
}
