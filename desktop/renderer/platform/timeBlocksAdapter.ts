import type { TimeBlocksRequest } from '@bridge/timeBlocks';
import { getDesktopBridge } from './bridge';

export const requestTimeBlocks: TimeBlocksRequest = (command) =>
  getDesktopBridge().timeBlocks(command);
