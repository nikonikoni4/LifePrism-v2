import { render, fireEvent, screen, waitFor } from '@testing-library/react';
import { expect, it, vi } from 'vitest';
import { ObjectStorage } from '@renderer/spaces/settings/ObjectStorage';
import { settingsCommand } from '@bridge/settings';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

const initial = {
  state: 'UNCONFIGURED',
  probe_mode: 'untested' as const,
  enabled: false,
  writable: false,
  auto: true,
  paused: false,
  pending: 0,
  pushed: 0,
  missing: 0,
  corrupt: 0,
  backup: 'unknown',
  restore: 'none',
  freeze: 'none',
};
const tested = {
  ...initial,
  writable: true,
  probe_mode: 'protected' as const,
  location: {
    endpoint: 'https://s3.cn-east-1.qiniucs.com/',
    region: 'cn-east-1',
    bucket: 'lifeprism',
    prefix: '',
  },
};
const ready = { ...tested, enabled: true, state: 'READY' };
const props = { peers: [], refresh: async () => undefined };

it('confirms creation and clears the one-time recovery display', async () => {
  request
    .mockReset()
    .mockResolvedValueOnce({ ...tested, recovery_key: 'example-once' })
    .mockResolvedValue(ready);
  render(<ObjectStorage {...props} status={tested} />);
  expect(screen.queryByLabelText('保险库恢复密钥')).toBeNull();
  fireEvent.click(screen.getByText('生成恢复密钥'));
  await screen.findByText('example-once');
  expect(request).toHaveBeenCalledTimes(1);
  fireEvent.click(screen.getByText('已保存密钥，创建保险库'));
  await waitFor(() => expect(screen.queryByText('example-once')).toBeNull());
  expect(request).toHaveBeenLastCalledWith({
    kind: 's3',
    action: 'init',
    data: { passphrase: '', recovery_key: 'example-once' },
  });
  expect(settingsCommand.safeParse({ kind: 's3', action: '../other', data: {} }).success).toBe(false);
  expect(settingsCommand.safeParse({ kind: 's3', action: 'sync', data: { admin_seed: 'x' } }).success).toBe(
    false,
  );
});

it('validates fields then saves before probing without including keys in the probe', async () => {
  request.mockReset().mockResolvedValue(tested);
  render(<ObjectStorage {...props} status={initial} />);
  const fill = (label: string, value: string) =>
    fireEvent.change(screen.getByLabelText(label), { target: { value } });
  fill('HTTPS 端点', ' https://s3.cn-east-1.qiniucs.com/ ');
  fill('区域', '华东-浙江');
  fill('存储桶', 'lifeprism');
  fill('访问密钥 ID', 'test-id');
  fill('访问密钥', 'test-secret');
  const save = screen.getByText('保存并检测连接');
  fireEvent.click(save);
  expect(request).not.toHaveBeenCalled();
  expect(screen.getByRole('alert')).toHaveTextContent('cn-east-1');
  expect(screen.getAllByText('必填')).toHaveLength(5);
  expect(screen.getByText('可选')).toBeTruthy();
  fill('区域', 'cn-east-1');
  fireEvent.click(save);
  await screen.findByText(/检测通过/);
  expect(request).toHaveBeenNthCalledWith(1, {
    kind: 's3',
    action: 'config',
    data: {
      ...tested.location,
      access_key: 'test-id',
      secret_key: 'test-secret',
    },
  });
  expect(request).toHaveBeenNthCalledWith(2, { kind: 's3', action: 'probe', data: {} });
  for (const label of ['访问密钥 ID', '访问密钥']) expect(screen.getByLabelText(label)).toHaveValue('');
});

it('explains missing configuration on a saved connection check', async () => {
  request.mockReset().mockRejectedValue(new Error('LocalApiError: S3_NOT_CONFIGURED'));
  render(<ObjectStorage {...props} status={{ ...initial, location: tested.location }} />);
  fireEvent.click(screen.getByText('重新检测存储桶'));
  await screen.findByText(/请先保存连接/);
  expect(request).toHaveBeenCalledTimes(1);
});

it('shows a risk summary and separates read-only access from failed checks', () => {
  const status = {
    ...ready,
    probe_mode: 'compatible' as const,
    probe_issues: ['update', 'create', 'multipart'],
  };
  const view = render(<ObjectStorage {...props} status={status} />);
  fireEvent.click(screen.getByText(/同时修改同一文件/));
  expect(screen.getByText(/版本更新、同名文件创建、分片上传/)).toBeVisible();
  view.rerender(<ObjectStorage {...props} status={{ ...status, writable: false }} />);
  expect(screen.getByText(/只读恢复状态/)).toBeVisible();
  expect(screen.getByText('仅拉取更新')).toBeVisible();
  view.rerender(
    <ObjectStorage
      {...props}
      status={{ ...initial, probe_mode: 'blocked', probe_issues: ['S3_ACCESS_DENIED'] }}
    />,
  );
  expect(screen.getByRole('alert')).toHaveTextContent('访问被拒绝');
  expect(screen.queryByText('生成恢复密钥')).toBeNull();
});

it('hides advanced fields and retains a local backup path', () => {
  Object.assign(HTMLDialogElement.prototype, {
    showModal(this: HTMLDialogElement) {
      this.open = true;
    },
    close(this: HTMLDialogElement) {
      this.open = false;
    },
  });
  render(<ObjectStorage {...props} status={ready} />);
  expect(screen.queryByLabelText('本地备份编号')).toBeNull();
  expect(screen.queryByLabelText('保险库恢复密钥')).toBeNull();
  fireEvent.click(screen.getByText('备份与恢复'));
  fireEvent.click(screen.getByText('从本地备份恢复'));
  expect(screen.getByLabelText('本地备份编号')).toBeVisible();
  expect(screen.getByText('确认从本地备份恢复')).toBeDisabled();
});

it('guides setup without showing maintenance or recovery inputs', () => {
  render(
    <ObjectStorage
      peers={[]}
      status={{
        state: 'UNCONFIGURED',
        probe_mode: 'untested',
        enabled: false,
        writable: false,
        auto: true,
        paused: false,
        pending: 0,
        pushed: 0,
        missing: 0,
        corrupt: 0,
        backup: 'unknown',
        restore: 'none',
        freeze: 'none',
      }}
      refresh={async () => undefined}
    />,
  );
  expect(screen.getByRole('button', { name: '保存并检测连接' })).toBeVisible();
  expect(screen.queryByLabelText('退服票据')).toBeNull();
  expect(screen.queryByLabelText('恢复密钥')).toBeNull();
});

it('does not probe when persisting a changed location fails', async () => {
  request.mockReset().mockRejectedValue(new Error('S3_BUCKET_SWITCH_REQUIRES_RESET'));
  render(<ObjectStorage {...props} status={ready} />);
  fireEvent.click(screen.getByText('连接设置'));
  expect(screen.getByLabelText('存储桶')).toHaveValue('lifeprism');
  expect(screen.getByLabelText('访问密钥')).toHaveValue('');
  fireEvent.change(screen.getByLabelText('存储桶'), { target: { value: 'other' } });
  fireEvent.change(screen.getByLabelText('访问密钥 ID'), { target: { value: 'demo-id' } });
  fireEvent.change(screen.getByLabelText('访问密钥'), { target: { value: 'demo-secret' } });
  fireEvent.click(screen.getByText('保存并检测连接'));
  expect(await screen.findByRole('alert')).toHaveTextContent('已绑定存储位置');
  expect(request).toHaveBeenCalledTimes(1);
  expect(request).toHaveBeenCalledWith(expect.objectContaining({ action: 'config' }));
});
