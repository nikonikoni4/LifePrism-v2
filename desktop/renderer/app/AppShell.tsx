import React, { Suspense, useEffect, useMemo, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { backendAdapter } from '@renderer/platform/backendAdapter';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { useShellOptions } from '@renderer/platform/useShellOptions';
import {
  registerQuitFlushHandler,
  runAllQuitFlushHandlers,
} from '@renderer/platform/quitFlushRegistry';
import { windowAdapter } from '@renderer/platform/windowAdapter';
import { WidgetRegistry } from '@renderer/shared/widgets';
import type { PageNavContext } from '@renderer/shared/navigation';
import { ErrorBoundary } from '@renderer/shared/ui/ErrorBoundary';
import { appCatalog } from './catalog';
import { ChatFrame } from './ChatFrame';
import { useIncomingSync } from './useIncomingSync';
import {
  createNavStore,
  getActiveVisit,
  getBackLabel,
  getHighlightedDockSpace,
} from './navStore';

const useWindowNavStore = createNavStore(appCatalog, 'home');

export const AppShell: React.FC = () => {
  const queryClient = useQueryClient();
  const shell = useShellOptions();
  const status = useBackendStatusStore((s) => s.status);
  const setStatus = useBackendStatusStore((s) => s.setStatus);
  useIncomingSync(status);
  const prevInstanceIdRef = useRef<string | null>(null);
  const [chatInstance, setChatInstance] = useState(0);

  const nav = useWindowNavStore((s) => s.nav);
  const selectSpace = useWindowNavStore((s) => s.selectSpace);
  const pushTarget = useWindowNavStore((s) => s.pushTarget);
  const replaceTarget = useWindowNavStore((s) => s.replaceTarget);
  const goBack = useWindowNavStore((s) => s.goBack);

  // Window-scoped lifecycle registration: stays active across ALL space/page switches (P0-04 + P2-02)
  useEffect(() => {
    const unregisterFlushHandlers: Array<() => void> = [];
    for (const mod of appCatalog.modules) {
      if (mod.lifecycle?.flushForQuit) {
        unregisterFlushHandlers.push(registerQuitFlushHandler(mod.lifecycle.flushForQuit));
      }
    }

    let active = true;
    const applyStatus = (next: typeof status) => {
      if (!active) return;
      const prevInstanceId = prevInstanceIdRef.current;
      const instanceChanged =
        Boolean(prevInstanceId) &&
        Boolean(next.instanceId) &&
        prevInstanceId !== next.instanceId;

      if (next.instanceId) {
        prevInstanceIdRef.current = next.instanceId;
      }

      if (instanceChanged) {
        void (async () => {
          for (const mod of appCatalog.modules) {
            await mod.lifecycle?.onInstanceChanging?.(next.instanceId);
          }
          if (!active) return;
          queryClient.clear();
          setChatInstance((key) => key + 1);
          setStatus(next);
        })();
        return;
      }

      setStatus(next);
    };

    void backendAdapter.getStatus().then(applyStatus).catch(() => {});
    const unsubStatus = backendAdapter.onStatusChanged(applyStatus);

    const unsubData = backendAdapter.onDataChanged((ev) => {
      const currentStatus = useBackendStatusStore.getState().status;
      if (currentStatus.instanceId && ev.instanceId !== currentStatus.instanceId) {
        return;
      }
      for (const mod of appCatalog.modules) {
        mod.lifecycle?.onDataChanged?.(ev, queryClient);
      }
    });

    const unsubQuit = windowAdapter.onFlushBeforeQuit((req) => {
      void runAllQuitFlushHandlers().then((result) =>
        windowAdapter.confirmQuitReady(req.requestId, result.ok, result.reason),
      );
    });

    return () => {
      active = false;
      unsubStatus();
      unsubData();
      unsubQuit();
      for (const unregister of unregisterFlushHandlers) {
        unregister();
      }
    };
  }, [queryClient, setStatus]);

  const activeVisit = getActiveVisit(nav);
  const highlightedSpace = getHighlightedDockSpace(nav);
  const backLabel = getBackLabel(nav, appCatalog);
  const targetDecl = appCatalog.targetsById.get(activeVisit.target.targetId);

  const pageNav = useMemo<PageNavContext>(
    () => ({
      visitId: activeVisit.visitId,
      visitKey: activeVisit,
      canGoBack: nav.spaceStacks[nav.activeStackSpace].length > 1,
      backLabel,
      pushTarget,
      replaceTarget,
      goBack,
      selectSpace,
    }),
    [
      activeVisit,
      backLabel,
      goBack,
      nav.activeStackSpace,
      nav.spaceStacks,
      pushTarget,
      replaceTarget,
      selectSpace,
    ],
  );

  const ActiveComponent = targetDecl?.component as
    | React.ComponentType<{ params: unknown; nav: PageNavContext }>
    | undefined;

  return (
    <ChatFrame
      transferEnabled={!shell.error && shell.data?.transfer === true}
      chatInstance={chatInstance}
      onVisit={(target) => {
        const allowed = window.dispatchEvent(new Event('lifeprism-before-navigation', { cancelable: true }));
        if (allowed) pushTarget(target);
        return allowed;
      }}
      entries={appCatalog.dockEntries}
      activeSpace={highlightedSpace}
      onSelectSpace={(space) => {
        const allowed = window.dispatchEvent(new Event('lifeprism-before-navigation', { cancelable: true }));
        if (allowed) selectSpace(space);
        return allowed;
      }}
    >
      {/* Non-blocking local backend status banner when starting / degraded */}
      {status.state !== 'ready' && (
        <div
          data-testid="backend-status-banner"
          role={status.state === 'error' ? 'alert' : 'status'}
          className="relative z-30 px-4 py-2 text-xs flex items-center justify-between gap-3 bg-[#EFE7D8] border-b border-[#DDD1BC] text-[#5A4C3C]"
        >
          <span>
            {status.state === 'starting' || status.state === 'restarting'
              ? '正在连接本地服务…'
              : `本地服务暂不可用：${status.errorDetail ?? '请重试'}`}
          </span>
          {status.state === 'error' && (
            <button
              type="button"
              onClick={() => void backendAdapter.restart()}
              className="px-2.5 py-1 rounded bg-[#8A6734] text-[#FAF8F3] hover:bg-[#755526] cursor-pointer"
            >
              重试
            </button>
          )}
        </div>
      )}

      {/* Single Active Full-Viewport Page */}
      <div className="relative flex-1 min-h-0 w-full overflow-hidden">
        <ErrorBoundary key={activeVisit.visitId} scopeLabel={targetDecl?.title}>
          <Suspense
            fallback={
              <div role="status" className="h-full w-full flex items-center justify-center text-sm text-[#60584e] bg-[#F5F2EA]">
                正在载入{targetDecl?.title ?? '页面'}…
              </div>
            }
          >
            {ActiveComponent ? (
              <WidgetRegistry.Provider value={appCatalog.widgets}>
                <ActiveComponent params={activeVisit.target.params} nav={pageNav} />
              </WidgetRegistry.Provider>
            ) : (
              <div className="h-full w-full flex items-center justify-center text-xs text-[#9E4732]">
                未找到目标页面：{activeVisit.target.targetId}
              </div>
            )}
          </Suspense>
        </ErrorBoundary>
      </div>
    </ChatFrame>
  );
};
