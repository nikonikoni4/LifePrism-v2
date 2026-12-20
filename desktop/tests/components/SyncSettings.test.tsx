import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { Sync } from '@renderer/spaces/settings/Sync';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

afterEach(() => {
  vi.restoreAllMocks();
  request.mockReset();
});

function mountSync() {
  const store = useBackendStatusStore.getState();
  store.setStatus({ ...store.status, state: 'ready', instanceId: 'win#abc123def456' });
  request.mockImplementation(async (raw: SettingsCommand) => {
    const cmd = settingsCommand.parse(raw);
    if (cmd.kind === 'host' || cmd.kind === 'network') {
      return {
        enabled: true,
        host_instance_id: 'win#abc123def456',
        port: 64306,
        lan_addresses: ['172.20.10.3'],
        tls_fingerprint: 'a'.repeat(64),
        mdns_service_name: 'win#abc123def456',
        mdns_service_type: '_lifeprism-sync._tcp.local.',
        error_code: null,
        error_detail: null,
      };
    }
    if (cmd.kind === 'peers') return [];
    if (cmd.kind === 'history') return { events: [] };
    if (cmd.kind === 'pair') {
      return {
        png: 'iVBORw0KGgo=',
        url: 'https://172.20.10.3:64306',
        pair_code: 'TESTCODE123',
        expires_at: new Date(Date.now() + 300_000).toISOString(),
      };
    }
    if (cmd.kind === 'probeSync') {
      return {
        ok: true,
        latencyMs: 6,
        url: 'https://172.20.10.3:64306',
        fingerprintMatched: true,
        mdnsActive: true,
        peerCount: 0,
        message: '同步服务正常（6 ms · TLS 指纹正常 · 局域网发现已广播 · 等待手机扫码配对）',
      };
    }
    throw new Error(`Unexpected command: ${cmd.kind}`);
  });
  Object.assign(HTMLDialogElement.prototype, { showModal: vi.fn(), close: vi.fn() });

  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <Sync
        shell={{
          developer: false,
          tray: true,
          sync: true,
          mirror: false,
          autostart: false,
          canAutostart: true,
        }}
        update={vi.fn()}
        busy={false}
      />
    </QueryClientProvider>,
  );
}

it('shows one-tap QR pairing and runs live sync probe on demand', async () => {
  mountSync();

  const pairBtn = await screen.findByRole('button', { name: /扫码配对/ });
  await waitFor(() => expect(pairBtn).toBeEnabled());

  // Advanced technical details are collapsed by default.
  const detailsEl = document.querySelector('details');
  expect(detailsEl).not.toBeNull();
  expect(detailsEl?.open).toBe(false);

  // Clicking 测试连接 probes the LAN sync host and renders the result banner.
  fireEvent.click(screen.getByRole('button', { name: /测试连接/ }));
  expect(await screen.findByText('连接测试通过')).toBeInTheDocument();
  expect(request).toHaveBeenCalledWith({ kind: 'probeSync', address: '172.20.10.3' });

  // Clicking 扫码配对 opens the QR modal directly.
  fireEvent.click(pairBtn);
  expect(await screen.findByAltText('一次性配对二维码')).toBeInTheDocument();
});
