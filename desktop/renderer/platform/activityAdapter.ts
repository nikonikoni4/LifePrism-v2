import type { ActivityRequest } from '@bridge/activity';
import { getDesktopBridge } from './bridge';
export const requestActivity: ActivityRequest = (command) => getDesktopBridge().activity(command);
