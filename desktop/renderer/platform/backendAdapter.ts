import type { BackendHealthDto, BackendStatusDto, DataChangeEventDto } from '@bridge/types';
import { getDesktopBridge } from './bridge';

export const backendAdapter = {
  getStatus(): Promise<BackendStatusDto> {
    return getDesktopBridge().backend.getStatus();
  },
  getHealth(): Promise<BackendHealthDto> {
    return getDesktopBridge().backend.getHealth();
  },
  restart(): Promise<BackendStatusDto> {
    return getDesktopBridge().backend.restart();
  },
  onStatusChanged(listener: (status: BackendStatusDto) => void): () => void {
    return getDesktopBridge().backend.onStatusChanged(listener);
  },
  onDataChanged(listener: (event: DataChangeEventDto) => void): () => void {
    return getDesktopBridge().backend.onDataChanged(listener);
  },
};
