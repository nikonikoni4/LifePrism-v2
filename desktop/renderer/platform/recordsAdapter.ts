import type { DesktopBridgeApi } from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const recordsAdapter: DesktopBridgeApi['records'] = {
  load: () => getDesktopBridge().records.load(),
  change: (input) => getDesktopBridge().records.change(input),
};
