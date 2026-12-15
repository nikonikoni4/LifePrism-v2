import type { ModuleDeclaration } from '@renderer/shared/navigation';
import { mediaKeys } from './api';

export const mediaModule: ModuleDeclaration = {
  moduleId: 'media',
  targets: [],
  lifecycle: {
    onDataChanged: (event, queryClient) => {
      if (event.scope === 'media') {
        void queryClient.invalidateQueries({ queryKey: mediaKeys.all(event.instanceId) });
      }
    },
  },
};
