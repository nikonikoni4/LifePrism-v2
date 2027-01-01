// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import { settingsCommand, type SettingsCommand } from '@bridge/settings';
import { createTransferPort } from '@renderer/features/transfer/transferPort';

const request = vi.hoisted(() => vi.fn());
vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: request }));

describe('personal transfer bridge', () => {
  it('allows only user commands, never peer receipts or service management', () => {
    for (const op of ['enable', 'disable', 'ack', 'pending']) {
      expect(settingsCommand.safeParse({ kind: 'personalTransfer', data: { op } }).success).toBe(false);
    }
  });

  it('validates chunks, payload digests and the peer that owns this draft', async () => {
    type Command = Extract<SettingsCommand, { kind: 'personalTransfer' }>['data'];
    const pieces: Array<Extract<Command, { op: 'push' }>> = [];
    let thread = 'a'.repeat(64);
    request.mockImplementation((raw: unknown) => {
      const cmd = settingsCommand.parse(raw);
      if (cmd.kind !== 'personalTransfer') throw new Error();
      const body = cmd.data;
      if (body.op === 'list') return { thread, notice: '', items: [] };
      if (body.op === 'copyImage') throw new Error('unexpected clipboard');
      if (body.thread !== thread) throw new Error('wrong target');
      if (body.op === 'sync') return { result: 'cloud' };
      if (body.op === 'push') {
        pieces.push(body);
        return { id: body.id, offset: body.offset + atob(body.data).length };
      }
      if (body.op === 'read') return pieces.find(part => part.id === body.id && part.offset === body.offset);
      return { id: body.id };
    });
    const port = createTransferPort();
    await expect(port.send('draft')).rejects.toThrow('连接手机');
    expect(await port.list()).toEqual([]);
    await expect(port.sync()).resolves.toBe('cloud');
    await port.send('合成消息');
    const first = pieces[0]!;
    expect(first.kind).toBe('text');
    expect(await (await port.read(first.id)).text()).toBe('合成消息');
    await port.retry(first.id);
    const bytes = new Uint8Array(384 * 1024 + 20);
    bytes.set([137, 80, 78, 71, 13, 10, 26, 10]);
    await port.send(new File([bytes], '测试.png'));
    expect(pieces).toHaveLength(3);
    const id = pieces[1]!.id;
    const image = await port.read(id);
    expect(image.type).toBe('image/png');
    expect(image.size).toBe(bytes.length);
    pieces[2]!.data = btoa('a'.repeat(20));
    await expect(port.read(id)).rejects.toThrow('校验失败');
    thread = 'b'.repeat(64);
    await expect(port.list()).rejects.toThrow('设备已切换');
    await expect(port.sync()).rejects.toThrow('wrong target');
    await expect(port.send('不能转给另一台手机')).rejects.toThrow('wrong target');
    expect(pieces).toHaveLength(3);
  });
});
