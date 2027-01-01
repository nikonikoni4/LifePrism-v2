import { z } from 'zod';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import type { TransferPort } from './TransferPanel';

const chunk = 384 * 1024;
const limit = 8 * 1024 * 1024;
const id = z.string().regex(/^[a-f0-9]{32}$/);
const hash = z.string().regex(/^[a-f0-9]{64}$/);
const kind = z.enum(['text', 'image', 'file']);
const size = z.int().positive().max(limit);
const snapshot = z.object({
  thread: hash, notice: z.string(),
  items: z.array(z.object({
    id, kind, size, name: z.string(), text: z.string(), mine: z.boolean(),
    createdAt: z.int(), expiresAt: z.int(),
    status: z.enum(['pending', 'sent', 'delivered', 'failed']),
  })),
});
const piece = z.object({
  id, kind, name: z.string(), created: z.int(), total: size, digest: hash,
  offset: z.int().nonnegative(), data: z.string().min(1).max(chunk * 4 / 3),
});

async function digest(bytes: Uint8Array<ArrayBuffer>) {
  const result = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
  return Array.from(result, b => b.toString(16).padStart(2, '0')).join('');
}

function encode(bytes: Uint8Array) {
  let value = '';
  for (let start = 0; start < bytes.length; start += 8192) {
    value += String.fromCharCode(...bytes.subarray(start, start + 8192));
  }
  return btoa(value);
}

function mime(bytes: Uint8Array) {
  const starts = (...prefix: number[]) => prefix.every((byte, i) => byte === bytes[i]);
  if (starts(137, 80, 78, 71, 13, 10, 26, 10)) return 'image/png';
  if (starts(255, 216, 255)) return 'image/jpeg';
  if (starts(71, 73, 70, 56, 55, 97) || starts(71, 73, 70, 56, 57, 97)) return 'image/gif';
  if (starts(82, 73, 70, 70) && String.fromCharCode(...bytes.slice(8, 12)) === 'WEBP') return 'image/webp';
  return 'application/octet-stream';
}

// Copy the full-resolution frame, independent of the size of the on-screen preview.
export async function copyTransferImage(image: HTMLImageElement) {
  const { naturalWidth: width, naturalHeight: height } = image;
  if (!width || !height || width * height > 32_000_000) throw new Error('图片尺寸超限');
  const canvas = document.createElement('canvas');
  canvas.width = width;
  canvas.height = height;
  const context = canvas.getContext('2d');
  if (!context) throw new Error('无法读取图片');
  context.drawImage(image, 0, 0);
  const blob = await new Promise<Blob | null>(resolve => canvas.toBlob(resolve, 'image/png'));
  if (!blob || blob.size > 32 * 1024 * 1024 || !image.isConnected) throw new Error('无法复制图片');
  const png = new Uint8Array(await blob.arrayBuffer());
  const reply = await requestSettings({ kind: 'personalTransfer', data: { op: 'copyImage', png } });
  z.object({ copied: z.literal(true) }).parse(reply);
}

// A session is bound to its first successfully loaded peer, including while picking a file.
export function createTransferPort(): TransferPort {
  let thread = '';
  let notice = '';
  function current() {
    if (!thread) throw new Error('请先连接手机。');
    return thread;
  }
  return {
    get ready() { return Boolean(thread); },
    get notice() { return notice; },
    async list() {
      const page = snapshot.parse(await requestSettings({ kind: 'personalTransfer', data: { op: 'list' } }));
      if (thread && thread !== page.thread) throw new Error('设备已切换，请重新打开传输助手。');
      thread = page.thread;
      notice = page.notice;
      return page.items;
    },
    async sync() {
      const reply = await requestSettings({ kind: 'personalTransfer', data: { op: 'sync', thread: current() } });
      return z.object({ result: z.enum(['cloud', 'lan', 'waiting']) }).parse(reply).result;
    },
    async send(payload) {
      const target = current();
      if (typeof payload !== 'string' && payload.size > limit) throw new Error('单个附件最多 8 MiB。');
      const bytes = typeof payload === 'string' ? new TextEncoder().encode(payload)
        : new Uint8Array(await payload.arrayBuffer());
      const type = typeof payload === 'string' ? 'text' : mime(bytes).startsWith('image/') ? 'image' : 'file';
      if (!bytes.length || (type === 'text' && bytes.length > 65536)) throw new Error('内容大小无效。');
      const meta = {
        thread: target, id: crypto.randomUUID().replaceAll('-', ''), created: Math.floor(Date.now() / 1000),
        name: typeof payload === 'string' ? '' : payload.name, total: bytes.length, digest: await digest(bytes),
      };
      for (let offset = 0; offset < bytes.length; offset += chunk) {
        const slice = bytes.subarray(offset, offset + chunk);
        const reply = await requestSettings({ kind: 'personalTransfer', data: {
          ...meta, op: 'push', kind: type, offset, data: encode(slice),
        } });
        z.object({ id: z.literal(meta.id), offset: z.literal(offset + slice.length) }).parse(reply);
      }
    },
    async retry(key) {
      const reply = await requestSettings({ kind: 'personalTransfer', data: { op: 'retry', thread: current(), id: key } });
      z.object({ id: z.literal(key) }).parse(reply);
    },
    async read(key) {
      const target = current();
      let bytes: Uint8Array<ArrayBuffer> | undefined;
      let first: z.infer<typeof piece> | undefined;
      for (let offset = 0; ; offset += chunk) {
        const part = piece.parse(await requestSettings({ kind: 'personalTransfer',
          data: { op: 'read', thread: target, id: key, offset } }));
        first ??= part;
        const data = Uint8Array.from(atob(part.data), c => c.charCodeAt(0));
        if (part.offset !== offset || part.id !== key || part.total !== first.total ||
          part.digest !== first.digest || part.kind !== first.kind || part.name !== first.name ||
          part.created !== first.created || data.length !== Math.min(chunk, part.total - offset)) {
          throw new Error('附件分片不完整。');
        }
        bytes ??= new Uint8Array(part.total);
        bytes.set(data, offset);
        if (offset + data.length === part.total) {
          if (await digest(bytes) !== first.digest) throw new Error('附件校验失败。');
          return new Blob([bytes], { type: part.kind === 'image' ? mime(bytes) : 'application/octet-stream' });
        }
      }
    },
  };
}
