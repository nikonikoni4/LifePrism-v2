type FlushHandler = () => Promise<{ ok: boolean; reason?: string }>;

const handlers = new Set<FlushHandler>();

export function registerQuitFlushHandler(handler: FlushHandler): () => void {
  handlers.add(handler);
  return () => {
    handlers.delete(handler);
  };
}

export async function runAllQuitFlushHandlers(): Promise<{ ok: boolean; reason?: string }> {
  for (const handler of handlers) {
    try {
      const result = await handler();
      if (!result.ok) {
        return result;
      }
    } catch (err) {
      return {
        ok: false,
        reason: err instanceof Error ? err.message : '退出前保护草稿失败',
      };
    }
  }
  return { ok: true };
}
