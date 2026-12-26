import type { DesktopBridgeApi } from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const recordsAdapter: DesktopBridgeApi['records'] = {
  load: (options) => getDesktopBridge().records.load(options),
  change: (input) => getDesktopBridge().records.change(input),
};
