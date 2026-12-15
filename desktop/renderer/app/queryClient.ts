import { QueryClient } from '@tanstack/react-query';

/**
 * Per-window TanStack QueryClient tailored for offline-first local Electron IPC:
 * - `networkMode: 'always'` so local SQLite/backend calls work with zero Internet connectivity
 * - Disabled automatic mutation retries (never blindly replay non-idempotent local writes)
 * - Disabled window-focus auto-refetch (main process coordinates explicit focus revalidation)
 */
export function createAppQueryClient(): QueryClient {
  return new QueryClient({
    defaultOptions: {
      queries: {
        networkMode: 'always',
        refetchOnWindowFocus: false,
        refetchOnReconnect: false,
        retry: 1,
      },
      mutations: {
        networkMode: 'always',
        retry: false,
      },
    },
  });
}
