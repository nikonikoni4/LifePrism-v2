import { create } from 'zustand';
import type { BackendStatusDto } from '@bridge/types';

interface BackendStatusState {
  status: BackendStatusDto;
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
  setStatus: (status) => set({ status }),
}));
