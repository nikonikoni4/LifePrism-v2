import type { QuitFlushRequestDto } from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const windowAdapter = {
  onFlushBeforeQuit(listener: (req: QuitFlushRequestDto) => void): () => void {
    return getDesktopBridge().window.onFlushBeforeQuit(listener);
  },
  confirmQuitReady(requestId: string, ok: boolean, reason?: string): Promise<void> {
    return getDesktopBridge().window.confirmQuitReady(requestId, ok, reason);
  },
  onFocusRevalidate(listener: () => void): () => void {
    return getDesktopBridge().window.onFocusRevalidate(listener);
  },
};

export const shellAdapter = {
  openExternalSafe(url: string): Promise<{ opened: boolean; reason?: string }> {
    return getDesktopBridge().shell.openExternalSafe(url);
  },
};
