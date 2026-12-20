import type { HomeLayout, CanvasView } from '@bridge/home';
import { getDesktopBridge } from './bridge';

export const homeAdapter = {
  load: (instanceId: string, view: CanvasView) =>
    getDesktopBridge().home({ action: 'load', instanceId, ...(view === 'home' ? {} : { view }) }),
  save: (instanceId: string, layout: HomeLayout, view: CanvasView) =>
    getDesktopBridge().home({ action: 'save', instanceId, layout, ...(view === 'home' ? {} : { view }) }),
};
