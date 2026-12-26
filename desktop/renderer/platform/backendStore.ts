import { create } from 'zustand';
import type { BackendStatusDto } from '@bridge/types';

interface BackendStatusState {
  status: BackendStatusDto;
  revisions: Record<string, number>;
  setStatus: (status: BackendStatusDto) => void;
}

const INITIAL_STATUS: BackendStatusDto = {
  state: 'starting',
  connectionGen: 0,
  instanceId: null,
  mirrorEnabled: true,
  syncEnabled: false,
  errorCode: null,
  errorDetail: null,
};

export const useBackendStatusStore = create<BackendStatusState>((set) => ({
  status: INITIAL_STATUS,
  revisions: {},
  setStatus: (status) => set((prev) => ({
    status,
    revisions: status.instanceId === prev.status.instanceId && status.connectionGen === prev.status.connectionGen
      ? prev.revisions : {},
  })),
}));
