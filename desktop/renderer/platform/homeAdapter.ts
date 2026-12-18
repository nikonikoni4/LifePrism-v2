import type { HomeLayout } from '@bridge/home';
import { getDesktopBridge } from './bridge';

export const homeAdapter = {
  load: (instanceId: string) => getDesktopBridge().home({ action: 'load', instanceId }),
  save: (instanceId: string, layout: HomeLayout) =>
    getDesktopBridge().home({ action: 'save', instanceId, layout }),
};
