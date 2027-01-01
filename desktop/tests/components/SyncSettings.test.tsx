import { QueryClientProvider } from '@tanstack/react-query';
import { act, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { Sync } from '@renderer/spaces/settings/Sync';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  request.mockReset();
});

function mountSync(
  paired = false,
  options?: {
    vaultReady?: boolean;
    recoverySaved?: boolean;
    changeError?: string;
    autoAfterRebuild?: boolean;
    probeOverride?: () => unknown;
    peersOverride?: () => unknown;
    syncRequestOverride?: (kind: 'requestSync' | 'syncRequestStatus' | 'cancelSyncRequest') => unknown;
  },
) {
  const store = useBackendStatusStore.getState();
  store.setStatus({ ...store.status, state: 'ready', instanceId: 'win#abc123def456' });
  let preferLan = false;
  let pending: SettingsCommand[] = [];
  request.mockImplementation(async (raw: SettingsCommand) => {
    const cmd = settingsCommand.parse(raw);
    if (cmd.kind === 's3') {
      if (cmd.action === 'channel') preferLan = !!cmd.data.prefer_lan;
      if (cmd.action === 'rebuild' && options?.changeError) throw new Error(options.changeError);
      if (cmd.action === 'lan-config-transfer') pending = [cmd];
      if (cmd.action === 'revoke-transfer') pending = [];
      return {
        prefer_lan: preferLan,
        ...(cmd.action === 'prepare-change' ? { change_id: 'a'.repeat(48), recovery_key: 'LP2-example' } : {}),
        recovery_saved: options?.recoverySaved,
        pending_transfers: pending.map((item) =>
          item.kind === 's3' ? { ...item.data, expires_at_ms: Date.now() + 120000 } : null,
        ),
        enabled: !!options?.vaultReady,
        state: options?.vaultReady ? 'READY' : 'UNCONFIGURED',
        writable: true,
        probe_mode: 'protected',
        freeze: 'none',
        restore: 'none',
        pending: cmd.action === 'rebuild' && options?.autoAfterRebuild !== undefined ? 2 : 0,
        auto: options?.autoAfterRebuild ?? true,
        pushed: 0,
      };
    }
    if (cmd.kind === 'device') {
      return {
        instance_id: 'win#abc123def456',
        device_name: '家用台式机',
        platform: 'windows',
        known_devices: [
          {
            scope: 'local',
            instance_id: 'win#abc123def456',
            display_name: '家用台式机',
            resolved_label: '家用台式机',
            platform: 'windows',
            last_seen_at: '2026-12-30T00:00:00.000000Z',
            updated_at: '2026-12-30T00:00:00.000000Z',
          },
        ],
      };
    }
    if (cmd.kind === 'setDeviceName') {
      return {
        instance_id: 'win#abc123def456',
        device_name: cmd.data.device_name,
        platform: 'windows',
        known_devices: [
          {
            scope: 'local',
            instance_id: 'win#abc123def456',
            display_name: cmd.data.device_name,
            resolved_label: cmd.data.device_name,
            platform: 'windows',
            last_seen_at: '2026-12-30T00:00:00.000000Z',
            updated_at: '2026-12-30T00:00:00.000000Z',
          },
        ],
      };
    }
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
    if (cmd.kind === 'peers') {
      if (options?.peersOverride) return options.peersOverride();
      return paired
        ? [
            {
              peer_id: 'paired',
              peer_instance_id: 'ios#test',
              display_name: 'Phone',
              is_revoked: false,
              created_at: '2026-12-21T00:00:00.000000Z',
              last_seen_at: null,
              last_hello_at: null,
              last_sync_at: null,
              last_activity_at: null,
              last_remote_ip: null,
              is_online: false,
              revoked_at: null,
            },
          ]
        : [];
    }
    if (cmd.kind === 'models')
      return {
        revision: 7,
        instance_id: 'win#abc123def456',
        secured: ['online'],
        config: {
          providers: [
            {
              id: 'online',
              name: 'DeepSeek',
              base_url: 'https://api.deepseek.com',
              models: [{ name: 'one' }],
            },
            { id: 'local', name: 'Ollama', base_url: 'http://localhost:11434/v1', models: [{ name: 'two' }] },
          ],
        },
      };
    if (cmd.kind === 'transferStatus') {
      return request.mock.calls.some(([c]) => c.kind === 'authorizeProviders')
        ? { grant_id: 'test', state: 'pending', remaining_seconds: 120 }
        : null;
    }
    if (cmd.kind === 'authorizeProviders')
      return { grant_id: 'test', state: 'pending', remaining_seconds: 120 };
    if (cmd.kind === 'revokeTransfer') return { grant_id: 'test', state: 'revoked', remaining_seconds: 0 };
    if (cmd.kind === 'history') return { events: [] };
    if (cmd.kind === 'requestSync' || cmd.kind === 'syncRequestStatus' || cmd.kind === 'cancelSyncRequest') {
      if (options?.syncRequestOverride) return options.syncRequestOverride(cmd.kind);
      return null;
    }
    if (cmd.kind === 'pair') {
      return {
        png: 'iVBORw0KGgo=',
        url: 'https://172.20.10.3:64306',
        pair_code: 'TESTCODE123',
        expires_at: new Date(Date.now() + 300_000).toISOString(),
      };
    }
    if (cmd.kind === 'probeSync') {
      if (options?.probeOverride) return options.probeOverride();
      return {
        ok: true,
        stage: 'host_ready_no_peers',
        latencyMs: 6,
        url: 'https://172.20.10.3:64306',
        port: 64306,
        fingerprintMatched: true,
        mdnsActive: true,
        peerCount: 0,
        verifiedPeerName: null,
        verifiedPeerIp: null,
        verifiedAt: null,
        checkedAt: new Date().toISOString(),
        message: '本机服务已监听 172.20.10.3:64306（mDNS 已广播），等待手机扫码配对。',
      };
    }
    throw new Error(`Unexpected command: ${cmd.kind}`);
  });
  Object.assign(HTMLDialogElement.prototype, {
    showModal(this: HTMLDialogElement) {
      this.open = true;
    },
    close(this: HTMLDialogElement) {
      this.open = false;
    },
  });

  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <Sync
        shell={{
          developer: false,
          transfer: false,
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

it('shows local host ready (not false phone-connected) when no peers are paired', async () => {
  mountSync();

  const pairBtn = await screen.findByRole('button', { name: /添加手机/ });
  await waitFor(() => expect(pairBtn).toBeEnabled());

  expect(screen.queryByText('高级网络与证书信息')).toBeNull();

  fireEvent.click(screen.getByRole('button', { name: /测试局域网连接/ }));
  expect(await screen.findByText('本机同步服务就绪')).toBeInTheDocument();
  expect(screen.queryByText('手机端连通正常')).not.toBeInTheDocument();
  expect(request).toHaveBeenCalledWith({ kind: 'probeSync', address: '172.20.10.3' });

  fireEvent.click(pairBtn);
  expect(await screen.findByAltText('一次性配对二维码')).toBeInTheDocument();
});

it('waits for real phone handshake and upgrades to verified only after phone hits host', async () => {
  let phoneArrived = false;
  mountSync(true, {
    probeOverride: () => ({
      ok: true,
      stage: 'host_ready_awaiting_peer',
      latencyMs: 5,
      url: 'https://172.20.10.3:64306',
      port: 64306,
      fingerprintMatched: true,
      mdnsActive: true,
      peerCount: 1,
      verifiedPeerName: null,
      verifiedPeerIp: null,
      verifiedAt: null,
      checkedAt: new Date().toISOString(),
      message: '本机服务已监听 172.20.10.3:64306（mDNS 已广播），但尚未收到手机实测握手。',
    }),
    peersOverride: () => [
      {
        peer_id: 'paired',
        peer_instance_id: 'ios#test',
        display_name: 'My iPhone',
        is_revoked: false,
        created_at: '2026-12-21T00:00:00.000000Z',
        last_seen_at: null,
        last_hello_at: phoneArrived ? new Date().toISOString() : null,
        last_sync_at: null,
        last_activity_at: phoneArrived ? new Date().toISOString() : null,
        last_remote_ip: phoneArrived ? '172.20.10.9' : null,
        is_online: false,
        revoked_at: null,
      },
    ],
  });

  await screen.findByText('My iPhone');
  fireEvent.click(screen.getByRole('button', { name: /测试局域网连接/ }));

  expect(await screen.findByText(/本机服务就绪，正在等待手机握手验证/)).toBeInTheDocument();
  expect(screen.queryByText('手机端连通正常')).not.toBeInTheDocument();

  // Simulate iPhone sending an authenticated /sync/v1/hello while Windows is polling.
  phoneArrived = true;
  await waitFor(
    () => {
      expect(screen.getByText('手机端连通正常')).toBeInTheDocument();
    },
    { timeout: 4000 },
  );
  expect(screen.getByText(/My iPhone（172\.20\.10\.9）/)).toBeInTheDocument();
});

it('shows honest troubleshooting warning instead of success when no phone handshake arrives', async () => {
  mountSync(true, {
    probeOverride: () => ({
      ok: true,
      stage: 'host_ready_awaiting_peer',
      latencyMs: 5,
      url: 'https://172.20.10.3:64306',
      port: 64306,
      fingerprintMatched: true,
      mdnsActive: true,
      peerCount: 1,
      verifiedPeerName: null,
      verifiedPeerIp: null,
      verifiedAt: null,
      checkedAt: new Date().toISOString(),
      message: '本机服务已监听 172.20.10.3:64306（mDNS 已广播），但尚未收到手机实测握手。',
    }),
  });

  await screen.findByText('Phone');
  fireEvent.click(screen.getByRole('button', { name: /测试局域网连接/ }));
  expect(await screen.findByText(/正在等待手机握手验证/)).toBeInTheDocument();

  // User cancels wait -> honest unverified host-only state with firewall/port guidance.
  await act(async () => {
    fireEvent.click(screen.getByRole('button', { name: '停止等待' }));
  });
  expect(await screen.findByText(/未验证手机连通/)).toBeInTheDocument();
  expect(screen.getByText(/TCP 端口 64306/)).toBeInTheDocument();
  expect(screen.queryByText('手机端连通正常')).not.toBeInTheDocument();
});

it.each([false, true])(
  'requires explicit model selection and optional credential consent (%s)',
  async (keys) => {
    mountSync(true);
    fireEvent.click(await screen.findByRole('button', { name: '管理 Phone' }));
    fireEvent.click(await screen.findByText('发送模型配置'));
    expect(await screen.findByRole('checkbox', { name: /Ollama/ })).toBeDisabled();
    expect(screen.getByText('发送配置')).toBeDisabled();
    fireEvent.click(screen.getByRole('checkbox', { name: /DeepSeek/ }));
    const consent = screen.getByRole('switch', { name: /API Key/ });
    expect(consent).toHaveAttribute('aria-checked', 'false');
    if (keys) fireEvent.click(consent);
    fireEvent.click(screen.getByText(keys ? '授权发送配置与密钥' : '发送配置'));
    expect(await screen.findByText('等待 iPhone 确认')).toBeInTheDocument();
    expect(request).toHaveBeenCalledWith({
      kind: 'authorizeProviders',
      data: {
        peer_id: 'paired',
        revision: 7,
        instance_id: 'win#abc123def456',
        provider_ids: ['online'],
        include_keys: keys,
      },
    });
    fireEvent.click(screen.getByText('撤回授权'));
    expect(await screen.findByText('已撤回授权')).toBeInTheDocument();
    expect(request).toHaveBeenCalledWith({
      kind: 'revokeTransfer',
      data: { peer_id: 'paired', grant_id: 'test' },
    });
  },
);

it('triggers Windows immediate sync, displays live completion summary, and supports cancel', async () => {
  let reqState: 'none' | 'pending' | 'completed' | 'cancelled' = 'none';
  mountSync(true, {
    peersOverride: () => [
      {
        peer_id: 'paired',
        peer_instance_id: 'ios#test',
        display_name: 'My iPhone',
        is_revoked: false,
        is_online: true,
        created_at: '2026-12-21T00:00:00.000000Z',
        last_seen_at: null,
        last_hello_at: null,
        last_sync_at: null,
        last_activity_at: null,
        last_remote_ip: '172.20.10.9',
        revoked_at: null,
      },
    ],
    syncRequestOverride: (kind) => {
      if (kind === 'requestSync') {
        reqState = 'pending';
      } else if (kind === 'cancelSyncRequest') {
        reqState = 'cancelled';
      }
      if (reqState === 'none') return null;
      return {
        request_id: 'req-1',
        state: reqState,
        requested_at: '2026-12-25T12:00:00.000000Z',
        expires_at: '2026-12-25T12:00:30.000000Z',
        remaining_seconds: reqState === 'pending' ? 28 : 0,
        peer_id: reqState === 'completed' ? 'paired' : null,
        peer_name: reqState === 'completed' ? 'My iPhone' : null,
        peer_ip: reqState === 'completed' ? '172.20.10.9' : null,
        completed_at: reqState === 'completed' ? '2026-12-25T12:00:04.000000Z' : null,
        summary:
          reqState === 'completed'
            ? {
                pulled_rows: 3,
                pushed_rows: 1,
                blobs_downloaded: 0,
                blobs_uploaded: 0,
                converged: true,
              }
            : null,
        error_detail: null,
        host_sync_seq: 12,
      };
    },
  });

  expect(await screen.findByText(/在线/)).toBeInTheDocument();
  const syncBtn = await screen.findByRole('button', { name: /立即同步/ });
  await waitFor(() => expect(syncBtn).toBeEnabled());

  fireEvent.click(syncBtn);
  expect(await screen.findByText(/正在等待手机响应同步/)).toBeInTheDocument();
  expect(request).toHaveBeenCalledWith({ kind: 'requestSync' });

  // Simulate iOS finishing sync on next poll tick.
  reqState = 'completed';
  expect(await screen.findByText('记录已同步', {}, { timeout: 3000 })).toBeInTheDocument();
  expect(screen.getByText(/拉取 3 · 推送 1/)).toBeInTheDocument();
  expect(screen.getByText(/附件状态请在手机确认/)).toBeInTheDocument();
});

const partial = {
  pulled_rows: 2,
  pushed_rows: 1,
  blobs_downloaded: 0,
  blobs_uploaded: 2,
  converged: false,
};

it.each([
  { summary: partial, label: '同步尚未收敛', detail: /请再次同步/ },
  { summary: null, label: '检测到同步活动', detail: /结果待确认/ },
])('distinguishes $label from a successful sync receipt', async ({ summary, label, detail }) => {
  mountSync(true, {
    syncRequestOverride: () => ({ request_id: 'r', state: 'completed', summary }),
  });
  expect(await screen.findByText(label)).not.toHaveClass('green');
  expect(screen.getByText(detail)).toBeInTheDocument();
  expect(screen.queryByText(/同步完成|两端数据已同步|记录已同步/)).not.toBeInTheDocument();
});

it.each([
  { state: 'pending', peer_id: null, action: '取消请求', result: '已取消同步请求' },
  { state: 'syncing', peer_id: 'phone', action: '停止等待', result: '已停止等待' },
])('offers $action for a $state request', async ({ state, peer_id, action, result }) => {
  let cancelled = false;
  mountSync(true, {
    syncRequestOverride: (kind) => {
      if (kind === 'cancelSyncRequest') cancelled = true;
      return { request_id: 'r', state: cancelled ? 'cancelled' : state, peer_id };
    },
  });
  fireEvent.click(await screen.findByRole('button', { name: action }));
  expect(await screen.findByText(result)).toBeInTheDocument();
  if (peer_id) expect(screen.getByText(/手机可能仍在同步/)).toBeInTheDocument();
  expect(request).toHaveBeenCalledWith({ kind: 'cancelSyncRequest' });
});

it('checks for a late receipt after an accepted request times out', async () => {
  vi.useFakeTimers();
  let finished = false;
  mountSync(true, {
    syncRequestOverride: () => ({
      request_id: 'r',
      peer_id: 'phone',
      state: finished ? 'completed' : 'expired',
      summary: finished ? { ...partial, converged: true } : null,
    }),
  });
  await act(() => vi.advanceTimersByTimeAsync(100));
  expect(screen.getByText('等待同步结果超时')).toBeInTheDocument();
  finished = true;
  await act(() => vi.advanceTimersByTimeAsync(12_000));
  expect(screen.getByText('记录已同步')).toBeInTheDocument();
  expect(screen.queryByText('等待同步结果超时')).not.toBeInTheDocument();
});

it('displays and updates local device name without altering instance_id', async () => {
  mountSync(false);

  fireEvent.click(await screen.findByRole('button', { name: '修改本机名称' }));
  const input = (await screen.findByLabelText('本机设备名称')) as HTMLInputElement;
  await waitFor(() => expect(input.value).toBe('家用台式机'));
  const saveBtn = screen.getByRole('button', { name: '保存名称' });
  expect(saveBtn).toBeDisabled();

  fireEvent.change(input, { target: { value: '书房主力电脑' } });
  expect(saveBtn).toBeEnabled();
  fireEvent.click(saveBtn);

  expect(await screen.findByText('已保存本机设备名称')).toBeInTheDocument();
  expect(request).toHaveBeenCalledWith({
    kind: 'setDeviceName',
    data: { device_name: '书房主力电脑' },
  });
});

it('defaults to direct sync until storage is enabled, with setup available from the cloud card', async () => {
  mountSync(true);
  await screen.findByText('Phone');
  expect(screen.getByRole('button', { name: '局域网同步' })).toHaveAttribute('aria-pressed', 'true');
  expect(screen.queryByText('授权云端同步')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: '云端同步' }));
  expect(await screen.findByText('创建加密保险库')).toBeVisible();
  fireEvent.click(screen.getByText('返回'));
  expect(screen.getByText('立即同步')).toBeVisible();
  expect(request.mock.calls.some(([c]) => c.kind === 's3' && c.action !== 'status')).toBe(false);
});

it('confirms a single complete grant and allows cancelling before claim', async () => {
  mountSync(true, { vaultReady: true });
  fireEvent.click(await screen.findByText('授权云端同步'));
  expect(screen.queryByText('仅连接信息')).toBeNull();
  expect(screen.getByText('确认授权')).toBeDisabled();
  fireEvent.change(screen.getByLabelText('保险库恢复密钥'), { target: { value: 'test-fixture' } });
  expect(request.mock.calls.some(([c]) => c.action === 'lan-config-transfer')).toBe(false);
  fireEvent.click(screen.getByText('确认授权'));
  await screen.findByText(/等待手机领取，剩余/);
  expect(request).toHaveBeenCalledWith({
    kind: 's3',
    action: 'lan-config-transfer',
    data: {
      peer_id: 'paired',
      credentials: true,
      decryption: true,
      write: true,
      recovery_key: 'test-fixture',
      passphrase: '',
    },
  });
  fireEvent.click(screen.getByText('撤回未领取的授权'));
  await screen.findByText('已撤回未领取的授权。');
});
it('uses two visible channel cards and routes manual sync via the selected channel', async () => {
  mountSync(true, { vaultReady: true });
  const cloud = await screen.findByRole('button', { name: '云端同步' });
  await waitFor(() => expect(cloud).toHaveAttribute('aria-pressed', 'true'));
  fireEvent.click(screen.getByRole('button', { name: '局域网同步' }));
  await waitFor(() => expect(cloud).toHaveAttribute('aria-pressed', 'false'));
  fireEvent.click(screen.getByText('立即同步'));
  await waitFor(() => expect(request).toHaveBeenCalledWith({ kind: 'requestSync' }));
  await waitFor(() => expect(cloud).toBeEnabled());
  fireEvent.click(cloud);
  await waitFor(() => expect(cloud).toHaveAttribute('aria-pressed', 'true'));
  fireEvent.click(screen.getByText('立即同步'));
  await waitFor(() => expect(request).toHaveBeenCalledWith({ kind: 's3', action: 'sync', data: {} }));
});

it('returns from connection editing to storage before leaving the settings page', async () => {
  mountSync(true, { vaultReady: true });
  await screen.findByText('授权云端同步');
  fireEvent.click(screen.getByText('对象存储'));
  fireEvent.click(screen.getByText('连接设置'));
  expect(screen.getByLabelText('存储桶')).toBeVisible();
  fireEvent.click(screen.getByText('返回'));
  expect(screen.queryByLabelText('存储桶')).toBeNull();
  expect(screen.getByText('连接设置')).toBeVisible();
  fireEvent.click(screen.getByText('返回'));
  expect(screen.getByText('授权云端同步')).toBeVisible();
});

it('uses Windows Hello for a complete grant without asking for the saved key', async () => {
  mountSync(true, { vaultReady: true, recoverySaved: true });
  fireEvent.click(await screen.findByText('授权云端同步'));
  expect(screen.queryByLabelText('保险库恢复密钥')).toBeNull();
  fireEvent.click(screen.getByText('确认授权'));
  expect(await screen.findByText(/等待手机领取，剩余/)).toBeVisible();
  expect(request).toHaveBeenCalledWith({
    kind: 's3',
    action: 'lan-config-transfer',
    data: {
      peer_id: 'paired',
      credentials: true,
      decryption: true,
      write: true,
      recovery_key: '',
      passphrase: '',
    },
  });
});
it('takes the owner directly from a missing key to safe rebuild', async () => {
  mountSync(true, { vaultReady: true });
  fireEvent.click(await screen.findByText('授权云端同步'));
  fireEvent.click(screen.getByText('密钥丢失，用本机数据重建'));
  expect(await screen.findByText('用本机数据重建')).toBeVisible();
  expect(screen.getByText('检查本机数据')).toBeVisible();
  expect(screen.queryByText(/同时删除/)).toBeNull();
  expect(request.mock.calls.some(([c]) => c.action === 'disconnect' || c.action === 'rebuild')).toBe(false);
});

it('keeps the invitation unsent when the owner cancels Windows Hello', async () => {
  mountSync(true, { vaultReady: true, recoverySaved: true });
  fireEvent.click(await screen.findByText('授权云端同步'));
  request.mockRejectedValueOnce(new Error('S3_HELLO_CANCELLED'));
  fireEvent.click(screen.getByText('确认授权'));
  expect(await screen.findByText(/已取消 Windows Hello 验证/)).toBeVisible();
  expect(screen.queryByText(/等待手机领取/)).toBeNull();
  expect(screen.getByText('确认授权')).toBeEnabled();
});

it.each([
  ['S3_CHANGE_EXPIRED', /确认已失效/],
  ['S3_CHANGE_STALE', /本次确认与所选操作或密钥不一致/],
  ['S3_CHANGE_COPY_CHANGED', /本机备份与迁移副本不一致/],
  ['S3_CHANGE_EDITED', /备份后有新的编辑/],
  ['S3_BINDING_CHANGED', /绑定已更改/],
] as const)('clears obsolete storage confirmation after %s', async (changeError, feedback) => {
  mountSync(true, { vaultReady: true, changeError });
  fireEvent.click(await screen.findByText('授权云端同步'));
  fireEvent.click(screen.getByText('密钥丢失，用本机数据重建'));
  fireEvent.click(await screen.findByText('检查本机数据'));
  fireEvent.click(await screen.findByLabelText(/我已确认本机记录完整/));
  fireEvent.click(screen.getByText('验证并开始迁移'));
  expect(await screen.findByText(feedback)).toBeVisible();
  expect(screen.queryByText('LP2-example')).toBeNull();
  expect(screen.getByText('检查本机数据')).toBeEnabled();
  fireEvent.click(screen.getByText('检查本机数据'));
  expect(await screen.findByText('验证并开始迁移')).toBeDisabled();
});

it.each([
  ['S3_CHANGE_REMOTE_CHANGED', /云端清单.*变化/],
  ['S3_CHANGE_HISTORY', /云端记录.*校验/],
  ['S3_CHANGE_BLOBS', /云端附件.*校验/],
  ['S3_KEY_SAVE_FAILED', /本机.*设备密钥/],
  ['S3_VAULT_MISSING', /找不到云端密钥文件/],
] as const)('reports the failed rebuild step and keeps the same recovery key for retry after %s', async (changeError, feedback) => {
  mountSync(true, { vaultReady: true, changeError });
  fireEvent.click(await screen.findByText('授权云端同步'));
  fireEvent.click(screen.getByText('密钥丢失，用本机数据重建'));
  fireEvent.click(await screen.findByText('检查本机数据'));
  fireEvent.click(await screen.findByLabelText(/我已确认本机记录完整/));
  fireEvent.click(screen.getByText('验证并开始迁移'));
  expect(await screen.findByText(feedback)).toBeVisible();
  expect(screen.getByText('LP2-example')).toBeVisible();
  expect(screen.getByText('验证并开始迁移')).toBeEnabled();
  expect(screen.queryByText(/未能核实云端数据和密钥/)).toBeNull();
});

it.each([
  [true, /新增记录将自动补传/],
  [false, /新增记录待上传.*立即同步/],
] as const)('explains pending uploads after rebuild with automatic sync %s', async (autoAfterRebuild, text) => {
  mountSync(true, { vaultReady: true, autoAfterRebuild });
  fireEvent.click(await screen.findByText('授权云端同步'));
  fireEvent.click(screen.getByText('密钥丢失，用本机数据重建'));
  fireEvent.click(await screen.findByText('检查本机数据'));
  fireEvent.click(await screen.findByLabelText(/我已确认本机记录完整/));
  fireEvent.click(screen.getByText('验证并开始迁移'));
  expect(await screen.findByText(text)).toHaveTextContent(/我的手机.*重新授权/);
  expect(screen.queryByText('LP2-example')).toBeNull();
});
