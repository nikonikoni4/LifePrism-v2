import type { TimeBlocksRequest } from '@bridge/timeBlocks';
import { getDesktopBridge } from './bridge';

const STALE_BRIDGE_ERROR =
  '时段记录桥接接口尚未加载（当前桌面端仍在使用旧版 preload），请重启 LifePrism 桌面应用后再试';

export const requestTimeBlocks: TimeBlocksRequest = (command) => {
  const bridge = getDesktopBridge();
  if (typeof bridge.timeBlocks !== 'function') {
    return Promise.reject(new Error(STALE_BRIDGE_ERROR));
  }
  return bridge.timeBlocks(command);
};
