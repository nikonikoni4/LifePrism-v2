import type { HabitsRequest } from '@bridge/habits';
import { getDesktopBridge } from './bridge';

export const requestHabits: HabitsRequest = (command) => getDesktopBridge().habits(command);
