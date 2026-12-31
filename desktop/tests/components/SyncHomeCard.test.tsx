import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { HomeCommand, Widget } from '@bridge/home';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import type { DesktopBridgeApi } from '@bridge/types';
import { appCatalog } from '@renderer/app/catalog';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { WidgetRegistry, defaultWidgets } from '@renderer/shared/widgets';
import HomePage from '@renderer/spaces/home/HomePage';

const initial = useBackendStatusStore.getState().status;

afterEach(() => {
  cleanup();
  useBackendStatusStore.setState({ status: initial });
  delete window.lifeprism;
  vi.restoreAllMocks();
});

function mountHomeWithSync(size: 's' | 'm' = 's', converged: boolean | null = true, cloud?: boolean) {
  let reqState: 'none' | 'pending' | 'completed' | 'cancelled' = 'none';
  const settings = vi.fn(async (raw: SettingsCommand) => {
    const cmd = settingsCommand.parse(raw);
    if (cmd.kind === 's3' && cmd.action === 'status')
      return { enabled: cloud !== undefined, prefer_lan: cloud === false, writable: true, pending: 0 };
    if (cmd.kind === 's3' && cmd.action === 'sync')
      return { enabled: true, prefer_lan: false, writable: true, pending: 0 };
    if (cmd.kind === 'host' || cmd.kind === 'network') {
      return {
        enabled: true,
        host_instance_id: 'win#abc123def456',
        protocol_version: 2,
        port: 64306,
        lan_addresses: ['192.168.1.20'],
        tls_fingerprint: 'a'.repeat(64),
        mdns_service_name: 'win#abc123def456',
        mdns_service_type: '_lifeprism-sync._tcp.local.',
        error_code: null,
        error_detail: null,
      };
    }
    if (cmd.kind === 'peers') {
      return [
        {
          peer_id: 'p1',
          peer_instance_id: 'ios#peer1',
          display_name: 'My iPhone',
          created_at: '2026-12-21T00:00:00.000000Z',
          last_seen_at: null,
          last_hello_at: null,
          last_sync_at: '2026-12-25T10:15:00.000000Z',
          last_activity_at: '2026-12-25T10:15:00.000000Z',
          last_remote_ip: '192.168.1.55',
          is_online: true,
          revoked_at: null,
          is_revoked: false,
        },
      ];
    }
    if (cmd.kind === 'history') {
      return {
        events: [
          {
            device: 'My iPhone',
            operation: 'pull',
            status: 200,
            at: '2026-12-25T10:15:00.000000Z',
          },
        ],
      };
    }
    if (cmd.kind === 'requestSync') {
      reqState = 'pending';
    } else if (cmd.kind === 'cancelSyncRequest') {
      reqState = 'cancelled';
    }
    if (cmd.kind === 'requestSync' || cmd.kind === 'syncRequestStatus' || cmd.kind === 'cancelSyncRequest') {
      if (reqState === 'none') return null;
      return {
        request_id: 'home-req-1',
        state: reqState,
        requested_at: '2026-12-25T12:00:00.000000Z',
        expires_at: '2026-12-25T12:00:30.000000Z',
        remaining_seconds: reqState === 'pending' ? 25 : 0,
        peer_id: 'p1',
        peer_name: 'My iPhone',
        peer_ip: '192.168.1.55',
        completed_at: reqState === 'completed' ? '2026-12-25T12:00:02.000000Z' : null,
        summary:
          reqState === 'completed' && converged !== null
            ? {
                pulled_rows: 2,
                pushed_rows: 1,
                blobs_downloaded: 0,
                blobs_uploaded: 0,
                converged,
              }
            : null,
        error_detail: null,
        host_sync_seq: 9,
      };
    }
    if (cmd.kind === 'probeSync') {
      return {
        ok: true,
        stage: 'peer_verified',
        latencyMs: 5,
        url: 'https://192.168.1.20:64306',
        port: 64306,
        fingerprintMatched: true,
        mdnsActive: true,
        peerCount: 1,
        verifiedPeerName: 'My iPhone',
        verifiedPeerIp: '192.168.1.55',
        verifiedAt: '2026-12-25T12:00:00.000000Z',
        checkedAt: '2026-12-25T12:00:00.000000Z',
        message: '已收到 My iPhone（192.168.1.55）的实测握手，端到端连通正常。',
      };
    }
    throw new Error(`Unexpected command: ${cmd.kind}`);
  });

  const widgets: Widget[] = [{ id: 'sync-card', kind: 'settings.sync', size }];
  const home = vi.fn(async (cmd: HomeCommand) =>
    cmd.action === 'load' ? { version: 1, widgets } : cmd.layout,
  );
  const pushTarget = vi.fn();

  window.lifeprism = {
    home,
    settings,
  } as unknown as DesktopBridgeApi;

  useBackendStatusStore.setState({
    status: { ...initial, state: 'ready', instanceId: 'win#abc123def456' },
  });

  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <WidgetRegistry.Provider value={appCatalog.widgets}>
        <HomePage
          params={{}}
          nav={{
            visitId: 'home-sync-test',
            canGoBack: false,
            backLabel: null,
            pushTarget,
            replaceTarget: vi.fn(),
            selectSpace: vi.fn(),
            goBack: vi.fn(),
          }}
        />
      </WidgetRegistry.Provider>
    </QueryClientProvider>,
  );

  return {
    settings,
    pushTarget,
    setReqState: (next: typeof reqState) => {
      reqState = next;
    },
  };
}

describe('Home Sync & Connection widget (settings.sync)', () => {
  it.each([true, false])(
    'honors the selected sync channel even with a configured bucket (%s)',
    async (cloud) => {
      const { settings } = mountHomeWithSync('s', true, cloud);
      fireEvent.click(await screen.findByRole('button', { name: '立即同步' }));
      await waitFor(() =>
        expect(settings).toHaveBeenCalledWith(
          cloud ? { kind: 's3', action: 'sync', data: {} } : { kind: 'requestSync' },
        ),
      );
    },
  );
  it('registers in appCatalog and fresh default home layout', () => {
    expect(appCatalog.widgets.has('settings.sync')).toBe(true);
    const defaults = defaultWidgets([...appCatalog.widgets.values()], 'home');
    expect(defaults.some((w) => w.kind === 'settings.sync')).toBe(true);
  });

  it('renders Sync and Test Connection buttons in the same home card and opens sync settings', async () => {
    const { settings, pushTarget, setReqState } = mountHomeWithSync('s');

    expect(await screen.findByText('My iPhone 在线')).toBeInTheDocument();
    const syncBtn = screen.getByRole('button', { name: /立即同步/ });
    const testBtn = screen.getByRole('button', { name: /测试连接/ });
    expect(syncBtn).toBeEnabled();
    expect(testBtn).toBeEnabled();

    // Test connection from home widget.
    fireEvent.click(testBtn);
    expect(await screen.findByText('手机端连通正常')).toBeInTheDocument();
    expect(settings).toHaveBeenCalledWith({ kind: 'probeSync', address: '192.168.1.20' });

    // Trigger sync from the same home widget and verify cancel + completion.
    fireEvent.click(syncBtn);
    expect(await screen.findByRole('button', { name: '取消请求' })).toBeInTheDocument();
    expect(settings).toHaveBeenCalledWith({ kind: 'requestSync' });

    setReqState('completed');
    expect(await screen.findByText('记录已同步', {}, { timeout: 3000 })).toBeInTheDocument();
    expect(screen.getByText(/拉取 2 · 推送 1/)).toBeInTheDocument();
    expect(screen.getByText(/附件状态请在手机确认/)).toBeInTheDocument();

    // Jump directly to Settings -> 设备与同步 tab.
    fireEvent.click(screen.getByRole('button', { name: '打开设备同步' }));
    expect(pushTarget).toHaveBeenCalledWith({
      targetId: 'settings.home',
      params: { tab: 'sync' },
    });
  });

  it.each([
    { converged: false, label: '同步尚未收敛' },
    { converged: null, label: '检测到同步活动' },
  ])('shows $label for a partial or missing receipt', async ({ converged, label }) => {
    const { setReqState } = mountHomeWithSync('s', converged);
    fireEvent.click(await screen.findByRole('button', { name: /立即同步/ }));
    await screen.findByRole('button', { name: '取消请求' });
    setReqState('completed');
    expect(await screen.findByText(label, {}, { timeout: 3000 })).toHaveClass('warn');
    expect(screen.queryByText(/同步完成|两端数据已同步|记录已同步/)).not.toBeInTheDocument();
  });

  it('renders recent sync history column in wide (m) card mode', async () => {
    mountHomeWithSync('m');
    expect(await screen.findByText('最近同步')).toBeInTheDocument();
    expect(screen.getByText(/My iPhone · 拉取/)).toBeInTheDocument();
    await waitFor(() => expect(screen.getByRole('button', { name: /立即同步/ })).toBeEnabled());
  });
});
