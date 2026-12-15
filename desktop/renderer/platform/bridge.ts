import type { DesktopBridgeApi } from '@bridge/types';

declare global {
  interface Window {
    lifeprism?: DesktopBridgeApi;
  }
}

export function getDesktopBridge(): DesktopBridgeApi {
  if (typeof window === 'undefined' || !window.lifeprism) {
    throw new Error('桌面桥接接口不可用，请在 LifePrism Electron 桌面端内运行');
  }
  return window.lifeprism;
}
