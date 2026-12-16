import type { SettingsRequest } from '@bridge/settings';
import { getDesktopBridge } from './bridge';

export const requestSettings: SettingsRequest = (command) => getDesktopBridge().settings(command);
