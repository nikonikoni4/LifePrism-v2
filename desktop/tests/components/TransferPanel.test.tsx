import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { TransferPanel, type TransferItem, type TransferPort } from '@renderer/features/transfer';

function item(fields: Partial<TransferItem> = {}): TransferItem {
  const now = Math.floor(Date.now() / 1000);
  return {
    id: 'a', mine: true, kind: 'text', name: '', text: '去东门', size: 9,
    status: 'pending', createdAt: now, expiresAt: now + 604800, ...fields,
  };
}

function port(rows: TransferItem[] = []): TransferPort {
  return {
    list: vi.fn(async () => rows),
    sync: vi.fn(async () => 'cloud' as const),
    send: vi.fn(async () => {}),
    retry: vi.fn(async () => {}),
    read: vi.fn(async () => new Blob(['sample'], { type: 'image/png' })),
  };
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

describe('personal transfer', () => {
  it('runs one explicit exchange and keeps delivery distinct from a mailbox check', async () => {
    const adapter = port([item()]);
    let finish!: (result: 'waiting') => void;
    vi.mocked(adapter.sync).mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
    render(<TransferPanel port={adapter} />);
    await screen.findByText('待发送');
    const sync = screen.getByRole('button', { name: '立即同步' });
    fireEvent.click(sync);
    expect(sync).toBeDisabled();
    fireEvent.click(sync);
    expect(adapter.sync).toHaveBeenCalledTimes(1);
    await act(async () => finish('waiting'));
    expect(await screen.findByText(/等待手机连接/)).toBeVisible();
    expect(screen.queryByText('已送达')).toBeNull();
    vi.mocked(adapter.list).mockResolvedValue([item({ mine: false, text: '新消息' })]);
    fireEvent.click(sync);
    expect(await screen.findByText('新消息')).toBeVisible();
    expect(screen.getByText('已同步')).toBeVisible();
    vi.mocked(adapter.sync).mockRejectedValueOnce(new Error('sensitive'));
    fireEvent.click(sync);
    expect(await screen.findByRole('alert')).toHaveTextContent('同步失败');
    expect(screen.queryByText('已同步')).toBeNull();
    expect(screen.getByText('新消息')).toBeVisible();
  });

  it('offers image copy from the context menu and indicates success and failure', async () => {
    vi.stubGlobal('URL', { createObjectURL: () => 'blob:photo', revokeObjectURL: vi.fn() });
    const adapter = port([item({ kind: 'image', name: '测试.png' })]);
    const copy = vi.spyOn(await import('@renderer/features/transfer/transferPort'), 'copyTransferImage')
      .mockResolvedValueOnce(undefined).mockRejectedValueOnce(new Error('sensitive'));
    render(<TransferPanel port={adapter} />);
    const img = await screen.findByAltText('测试.png');
    fireEvent.contextMenu(img);
    const action = screen.getByRole('menuitem', { name: '复制图片' });
    fireEvent.click(action);
    expect(await screen.findByText('图片已复制')).toBeVisible();
    expect(copy).toHaveBeenCalledWith(img);
    expect(screen.queryByRole('menuitem')).toBeNull();
    fireEvent.contextMenu(img);
    fireEvent.click(screen.getByRole('menuitem', { name: '复制图片' }));
    expect(await screen.findByText(/复制失败/)).toBeVisible();
    expect(screen.queryByText('图片已复制')).toBeNull();
  });

  it('uses port receipts only, preserves a rejected draft and respects IME input', async () => {
    const adapter = port([item()]);
    vi.mocked(adapter.send).mockRejectedValueOnce(new Error('private error'));
    render(<TransferPanel port={adapter} />);
    await screen.findByText('待发送');
    const input = screen.getByRole('textbox');
    fireEvent.change(input, { target: { value: '周末见' } });
    fireEvent.keyDown(input, { key: 'Enter', isComposing: true });
    fireEvent.keyDown(input, { key: 'Enter', shiftKey: true });
    expect(adapter.send).not.toHaveBeenCalled();
    fireEvent.keyDown(input, { key: 'Enter' });
    expect(await screen.findByRole('alert')).toHaveTextContent('未发送');
    expect(input).toHaveValue('周末见');
    fireEvent.click(screen.getByRole('button', { name: '发送' }));
    await waitFor(() => expect(input).toHaveValue(''));
    expect(adapter.send).toHaveBeenLastCalledWith('周末见');
    expect(screen.queryByText('已送达')).toBeNull();
    expect(screen.queryByText('周末见')).toBeNull();
  });

  it('stages pasted images and dropped files, retrying only unsent items', async () => {
    const adapter = port();
    const photo = new File(['sample'], '湖畔.png', { type: 'image/png' });
    const pdf = new File(['doc'], '路线.pdf', { type: 'application/pdf' });
    vi.mocked(adapter.send).mockResolvedValueOnce().mockRejectedValueOnce(new Error());
    render(<TransferPanel port={adapter} />);
    const input = screen.getByRole('textbox');
    fireEvent.paste(input, { clipboardData: { files: [photo] } });
    fireEvent.drop(input, { dataTransfer: { files: [pdf] } });
    fireEvent.click(screen.getByRole('button', { name: '发送' }));
    await screen.findByRole('alert');
    expect(screen.queryByText(photo.name)).toBeNull();
    expect(screen.getByText(pdf.name)).toBeVisible();
    fireEvent.click(screen.getByRole('button', { name: '发送' }));
    await waitFor(() => expect(screen.queryByText(pdf.name)).toBeNull());
    expect(vi.mocked(adapter.send).mock.calls.map(([f]) => f)).toEqual([photo, pdf, pdf]);
  });

  it('copies incoming text, retries by id and does not fabricate delivery', async () => {
    const writeText = vi.fn(async () => {});
    vi.stubGlobal('navigator', { clipboard: { writeText } });
    const adapter = port([item({ mine: false }), item({ id: 'b', status: 'failed', text: '收到' })]);
    render(<TransferPanel port={adapter} />);
    fireEvent.click((await screen.findAllByRole('button', { name: '复制文字' }))[0]!);
    expect(writeText).toHaveBeenCalledWith('去东门');
    fireEvent.click(screen.getByRole('button', { name: '重试' }));
    await waitFor(() => expect(adapter.retry).toHaveBeenCalledWith('b'));
    expect(screen.queryByText('已送达')).toBeNull();
    expect(adapter.send).not.toHaveBeenCalled();
  });

  it('distinguishes relay acceptance from peer delivery on a subsequent poll', async () => {
    vi.useFakeTimers();
    const adapter = port([item({ status: 'delivered' })]);
    vi.mocked(adapter.list).mockResolvedValueOnce([item({ status: 'sent' })]);
    await act(async () => { render(<TransferPanel port={adapter} />); });
    expect(screen.getByText('已中转，等待接收')).toBeVisible();
    expect(screen.queryByText('已送达')).toBeNull();
    await act(async () => { await vi.advanceTimersByTimeAsync(3100); });
    expect(screen.getByText('已送达')).toBeVisible();
    expect(screen.queryByText('已中转，等待接收')).toBeNull();
  });

  it('checks UTF-8 and file byte limits before sending any part, treating unsupported images as files', async () => {
    const adapter = port();
    render(<TransferPanel port={adapter} />);
    const input = screen.getByRole('textbox');
    const send = screen.getByRole('button', { name: '发送' });
    fireEvent.change(input, { target: { value: '湖'.repeat(21846) } });
    fireEvent.click(send);
    expect(await screen.findByRole('alert')).toHaveTextContent('64 KiB');
    fireEvent.change(input, { target: { value: '湖'.repeat(21845) + '!' } });
    const big = new File([new Uint8Array(8 * 1024 * 1024 + 1)], '大文件.zip');
    const svg = new File(['svg'], '图片.svg', { type: 'image/svg+xml' });
    fireEvent.drop(input, { dataTransfer: { files: [big, svg] } });
    fireEvent.click(send);
    expect(screen.getByRole('alert')).toHaveTextContent('8 MiB');
    expect(adapter.send).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: '移除 大文件.zip' }));
    fireEvent.click(send);
    await waitFor(() => expect(adapter.send).toHaveBeenCalledTimes(2));
    expect(vi.mocked(adapter.send).mock.calls[1]?.[0]).toMatchObject({
      name: '图片.svg', type: 'application/octet-stream', size: 3,
    });
  });

  it('previews only raster image types and releases URLs when items disappear', async () => {
    const createObjectURL = vi.fn(() => 'blob:preview');
    const revokeObjectURL = vi.fn();
    vi.stubGlobal('URL', { createObjectURL, revokeObjectURL });
    const adapter = port([
      item({ kind: 'image', name: '湖.png', mine: false }),
      item({ id: 'b', kind: 'image', name: '假.jpg', mine: false }),
      item({ id: 'c', kind: 'file', name: '路线.pdf', mine: false }),
    ]);
    vi.mocked(adapter.read).mockImplementation(async id =>
      new Blob(['sample'], { type: id === 'a' ? 'image/png' : 'image/svg+xml' }));
    const view = render(<TransferPanel port={adapter} />);
    expect(await screen.findByAltText('湖.png')).toHaveAttribute('src', 'blob:preview');
    expect(screen.queryByAltText('假.jpg')).toBeNull();
    expect(screen.getByRole('button', { name: '保存 路线.pdf' })).toBeVisible();
    expect(adapter.read).not.toHaveBeenCalledWith('c');
    expect(createObjectURL).toHaveBeenCalledTimes(1);
    view.unmount();
    expect(revokeObjectURL).toHaveBeenCalledWith('blob:preview');
  });

  it('keeps the last receipt in view after a photo loads unless reading history', async () => {
    vi.stubGlobal('URL', { createObjectURL: () => 'blob:photo', revokeObjectURL: vi.fn() });
    render(<TransferPanel port={port([item({ kind: 'image', name: '竖图.png' })])} />);
    const image = await screen.findByAltText('竖图.png');
    const log = screen.getByRole('log');
    Object.defineProperties(log, { scrollHeight: { value: 820 }, clientHeight: { value: 400 } });
    fireEvent.load(image);
    expect(log.scrollTop).toBeGreaterThanOrEqual(420);
    log.scrollTop = 15;
    fireEvent.scroll(log);
    fireEvent.load(image);
    expect(log.scrollTop).toBe(15);
  });

  it('hides expired messages even when the next list request stalls', async () => {
    vi.useFakeTimers();
    const now = Math.floor(Date.now() / 1000);
    const adapter = port();
    vi.mocked(adapter.list)
      .mockResolvedValueOnce([item({ expiresAt: now + 4 }), item({ id: 'b', expiresAt: now, text: '旧消息' })])
      .mockReturnValue(new Promise(() => {}));
    await act(async () => { render(<TransferPanel port={adapter} />); });
    expect(screen.queryByText('旧消息')).toBeNull();
    expect(screen.getByText('去东门')).toBeVisible();
    await act(async () => { await vi.advanceTimersByTimeAsync(4100); });
    expect(screen.queryByText('去东门')).toBeNull();
  });

  it('saves a file as a byte download and releases the temporary URL', async () => {
    const createObjectURL = vi.fn((_blob: Blob) => 'blob:download');
    const revokeObjectURL = vi.fn();
    vi.stubGlobal('URL', { createObjectURL, revokeObjectURL });
    const click = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
    const adapter = port([item({ name: '路线.pdf', kind: 'file', mine: false })]);
    render(<TransferPanel port={adapter} />);
    fireEvent.click(await screen.findByRole('button', { name: '保存 路线.pdf' }));
    await waitFor(() => expect(revokeObjectURL).toHaveBeenCalledWith('blob:download'));
    expect(createObjectURL.mock.calls[0]?.[0].type).toBe('application/octet-stream');
    expect(click.mock.instances[0]).toHaveProperty('download', '路线.pdf');
  });

  it('discards previous drafts, stale downloads and pending batch work on port replacement', async () => {
    const before = port([item({ kind: 'file', name: '旧附件.txt' })]);
    const after = port([item({ text: '新设备' })]);
    let accept!: () => void;
    let finishRead!: (value: Blob) => void;
    vi.mocked(before.read).mockImplementation(() => new Promise(resolve => { finishRead = resolve; }));
    vi.mocked(before.send).mockImplementation(() => new Promise(resolve => { accept = resolve; }));
    const createObjectURL = vi.fn();
    vi.stubGlobal('URL', { createObjectURL });
    const view = render(<TransferPanel port={before} />);
    fireEvent.click(await screen.findByRole('button', { name: '保存 旧附件.txt' }));
    const editor = screen.getByRole('textbox');
    fireEvent.change(editor, { target: { value: '旧草稿' } });
    fireEvent.drop(editor, { dataTransfer: { files: [new File(['a'], '未发送附件.txt')] } });
    fireEvent.click(screen.getByRole('button', { name: '发送' }));
    view.rerender(<TransferPanel port={after} />);
    await screen.findByText('新设备');
    await act(async () => { accept(); finishRead(new Blob(['a'])); });
    expect(screen.getByRole('textbox')).toHaveValue('');
    expect(screen.queryByText('旧附件.txt')).toBeNull();
    expect(screen.queryByText('未发送附件.txt')).toBeNull();
    expect(before.send).toHaveBeenCalledTimes(1);
    expect(after.send).not.toHaveBeenCalled();
    expect(createObjectURL).not.toHaveBeenCalled();
  });
});
