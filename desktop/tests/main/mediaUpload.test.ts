// @vitest-environment node
import { mkdtemp, rm, writeFile, mkdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { MediaAttachmentDto } from '@bridge/types';
import {
  BYTES_AV_MAX_BYTES,
  detectMediaFormatFromBytes,
  extractClipboardMediaEntries,
  IMAGE_MAX_BYTES,
  parseUriListFilePaths,
  parseWindowsFileNameW,
  uploadMediaByteItems,
  uploadMediaFilePaths,
  type ClipboardItemLike,
} from '../../main/mediaUpload';

const PNG_SIG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00]);
const JPEG_SIG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]);
const GIF_SIG = new TextEncoder().encode('GIF89a\x01\x00\x01\x00');
const WEBP_SIG = new TextEncoder().encode('RIFF\x24\x00\x00\x00WEBPVP8 ');
const WAV_SIG = new TextEncoder().encode('RIFF\x24\x00\x00\x00WAVEfmt ');
const OGG_SIG = new TextEncoder().encode('OggS\x00\x02');
const WEBM_SIG = new Uint8Array([0x1a, 0x45, 0xdf, 0xa3, 0x9f, 0x42]);
const ID3_SIG = new TextEncoder().encode('ID3\x04\x00\x00');
const AAC_ADTS_SIG = new Uint8Array([0xff, 0xf1, 0x50, 0x80, 0x00, 0x1f]);

function makeIsoBmff(majorBrand: string, compatibleBrands: string[] = []): Uint8Array {
  const size = 16 + compatibleBrands.length * 4;
  const buf = new Uint8Array(size);
  const view = new DataView(buf.buffer);
  view.setUint32(0, size, false);
  buf.set(new TextEncoder().encode('ftyp'), 4);
  buf.set(new TextEncoder().encode(majorBrand.padEnd(4, ' ').slice(0, 4)), 8);
  compatibleBrands.forEach((b, i) => {
    buf.set(new TextEncoder().encode(b.padEnd(4, ' ').slice(0, 4)), 16 + i * 4);
  });
  return buf;
}

function makeAttachment(id: string, ext: string, sortOrder: number): MediaAttachmentDto {
  return {
    id,
    owner_type: 'diary',
    owner_id: '2026-12-19',
    sha256: 'a'.repeat(64),
    media_kind: ext === 'mp4' ? 'video' : ext === 'm4a' || ext === 'mp3' ? 'audio' : 'image',
    ext,
    mime_type: ext === 'png' ? 'image/png' : 'image/jpeg',
    size_bytes: 128,
    sort_order: sortOrder,
    transcript_text: null,
    created_at: '2026-12-19T12:00:00.000000Z',
    updated_at: '2026-12-19T12:00:00.000000Z',
    updated_by: 'win#a1b2c3d4e5f6',
    deleted_at: null,
    sync_seq: 1,
  };
}

function makeClipboardItem(map: Record<string, Blob>): ClipboardItemLike {
  return {
    types: Object.keys(map),
    getType: async (type: string) => {
      const value = map[type];
      if (!value) throw new Error(`Missing type ${type}`);
      return value;
    },
  };
}

describe('main/mediaUpload magic-byte sniffing & clipboard parsing', () => {
  const tempDirs: string[] = [];

  afterEach(async () => {
    for (const dir of tempDirs.splice(0)) {
      await rm(dir, { recursive: true, force: true });
    }
  });

  it('detects supported image, video, and audio magic headers and rejects forged files', () => {
    expect(detectMediaFormatFromBytes(PNG_SIG)).toMatchObject({ ext: 'png', kind: 'image' });
    expect(detectMediaFormatFromBytes(JPEG_SIG, { fileName: 'photo.jpeg' })).toMatchObject({
      ext: 'jpeg',
      kind: 'image',
    });
    expect(detectMediaFormatFromBytes(GIF_SIG)).toMatchObject({ ext: 'gif', kind: 'image' });
    expect(detectMediaFormatFromBytes(WEBP_SIG)).toMatchObject({ ext: 'webp', kind: 'image' });
    expect(detectMediaFormatFromBytes(makeIsoBmff('avif', ['mif1']))).toMatchObject({
      ext: 'avif',
      kind: 'image',
    });
    expect(detectMediaFormatFromBytes(makeIsoBmff('isom', ['mp42']))).toMatchObject({
      ext: 'mp4',
      kind: 'video',
    });
    expect(detectMediaFormatFromBytes(makeIsoBmff('M4A ', ['isom']))).toMatchObject({
      ext: 'm4a',
      kind: 'audio',
    });
    expect(
      detectMediaFormatFromBytes(makeIsoBmff('isom', ['mp42']), { fileName: 'voice.m4a' }),
    ).toMatchObject({ ext: 'm4a', kind: 'audio' });
    expect(detectMediaFormatFromBytes(WEBM_SIG)).toMatchObject({ ext: 'webm', kind: 'video' });
    expect(detectMediaFormatFromBytes(WAV_SIG)).toMatchObject({ ext: 'wav', kind: 'audio' });
    expect(detectMediaFormatFromBytes(OGG_SIG)).toMatchObject({ ext: 'ogg', kind: 'audio' });
    expect(detectMediaFormatFromBytes(ID3_SIG)).toMatchObject({ ext: 'mp3', kind: 'audio' });
    expect(detectMediaFormatFromBytes(AAC_ADTS_SIG)).toMatchObject({ ext: 'aac', kind: 'audio' });

    // Forged extension: plain text disguised as .png must be rejected.
    expect(
      detectMediaFormatFromBytes(new TextEncoder().encode('not a png at all'), {
        fileName: 'fake.png',
        mimeType: 'image/png',
      }),
    ).toBeNull();
    // Unsupported ISO BMFF (HEIC) must be rejected.
    expect(detectMediaFormatFromBytes(makeIsoBmff('heic', ['mif1']))).toBeNull();
  });

  it('parses RFC 2483 file:// URI lists and Windows UTF-16LE FileNameW buffers safely', () => {
    const uriList = [
      '# Explorer copied files',
      'https://example.com/ignored.png',
      'file:///C:/Users/Alice/Pictures/shot%201.png',
      'file:///C:/Users/Alice/Pictures/shot%201.png',
      'file:///D:/Clips/demo.mp4',
      'not a valid url',
    ].join('\r\n');

    const paths = parseUriListFilePaths(uriList);
    expect(paths).toHaveLength(2);
    expect(paths[0]).toMatch(/shot 1\.png$/);
    expect(paths[1]).toMatch(/demo\.mp4$/);

    const winPath = 'D:\\Photos\\screenshot.png\0\0';
    const utf16 = Buffer.from(winPath, 'utf16le');
    expect(parseWindowsFileNameW(new Uint8Array(utf16))).toBe('D:\\Photos\\screenshot.png');
  });

  it('prioritizes Explorer file paths over thumbnails, preserves original image MIME, and handles empty clipboard', async () => {
    // 1. Explorer copied files win over synthesized bitmap thumbnail.
    const fromExplorer = await extractClipboardMediaEntries({
      read: async () => [
        makeClipboardItem({
          'text/uri-list': new Blob(['file:///D:/Photos/a.jpg\r\nfile:///D:/Photos/b.png'], {
            type: 'text/uri-list',
          }),
          'image/png': new Blob([PNG_SIG], { type: 'image/png' }),
        }),
      ],
    });
    expect(fromExplorer.kind).toBe('filePaths');
    if (fromExplorer.kind === 'filePaths') {
      expect(fromExplorer.paths).toHaveLength(2);
    }

    // 2. Non-file URL in text/uri-list falls through to image MIME, preferring GIF over fallback PNG.
    const fromWebGif = await extractClipboardMediaEntries({
      read: async () => [
        makeClipboardItem({
          'text/uri-list': new Blob(['https://example.com/cat.gif'], { type: 'text/uri-list' }),
          'image/png': new Blob([PNG_SIG], { type: 'image/png' }),
          'image/gif': new Blob([GIF_SIG], { type: 'image/gif' }),
        }),
      ],
    });
    expect(fromWebGif.kind).toBe('bytes');
    if (fromWebGif.kind === 'bytes') {
      expect(fromWebGif.items).toHaveLength(1);
      expect(fromWebGif.items[0]?.mimeType).toBe('image/gif');
      expect(fromWebGif.items[0]?.fileName).toBe('剪贴板图片.gif');
    }

    // 3. Windows FileNameW fallback works when text/uri-list is absent.
    const fromFileNameW = await extractClipboardMediaEntries({
      read: async () => [
        makeClipboardItem({
          'electron application/osclipboard;format="FileNameW"': new Blob(
            [Buffer.from('C:\\Temp\\clip.mp4\0', 'utf16le')],
          ),
        }),
      ],
    });
    expect(fromFileNameW).toEqual({ kind: 'filePaths', paths: ['C:\\Temp\\clip.mp4'] });

    // 4. Plain text only -> empty.
    const textOnly = await extractClipboardMediaEntries({
      read: async () => [
        makeClipboardItem({
          'text/plain': new Blob(['hello world'], { type: 'text/plain' }),
        }),
      ],
    });
    expect(textOnly).toEqual({ kind: 'empty' });
  });

  it('validates byte batches (empty, forged, size limit) and uploads valid items sequentially', async () => {
    const uploadMediaBuffer = vi.fn(async (params) => ({
      item: makeAttachment(`att_${params.sortOrder}`, params.ext, params.sortOrder),
      connectionGen: params.connectionGen,
      instanceId: 'win#a1b2c3d4e5f6',
    }));

    // Build a synthetic oversized PNG byte view (> 20MB) and oversized MP4 (> 50MB).
    const hugePng = new Uint8Array(IMAGE_MAX_BYTES + 1);
    hugePng.set(PNG_SIG, 0);
    const hugeMp4 = new Uint8Array(BYTES_AV_MAX_BYTES + 1);
    hugeMp4.set(makeIsoBmff('isom', ['mp42']), 0);

    const result = await uploadMediaByteItems(
      { uploadMediaBuffer },
      [
        { fileName: 'shot.png', mimeType: 'image/png', bytes: PNG_SIG },
        { fileName: 'empty.png', mimeType: 'image/png', bytes: new Uint8Array(0) },
        {
          fileName: 'forged.png',
          mimeType: 'image/png',
          bytes: new TextEncoder().encode('plain text'),
        },
        { fileName: 'huge.png', mimeType: 'image/png', bytes: hugePng },
        { fileName: 'huge.mp4', mimeType: 'video/mp4', bytes: hugeMp4 },
        { fileName: 'anim.gif', mimeType: 'image/gif', bytes: GIF_SIG },
      ],
      {
        ownerType: 'diary',
        ownerId: '2026-12-19',
        connectionGen: 3,
        expectedInstanceId: 'win#a1b2c3d4e5f6',
        startSortOrder: 5,
      },
    );

    expect(result.items.map((x) => `${x.ext}@${x.sort_order}`)).toEqual(['png@5', 'gif@6']);
    expect(result.failures).toHaveLength(4);
    expect(result.failures[0]?.reason).toContain('文件为空');
    expect(result.failures[1]?.reason).toContain('不支持的文件格式');
    expect(result.failures[2]?.reason).toContain('20 MB');
    expect(result.failures[3]?.reason).toContain('50 MB');
    expect(uploadMediaBuffer).toHaveBeenCalledTimes(2);
  });

  it('rejects directories and unsupported extensions when uploading copied local file paths', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'lifeprism-media-test-'));
    tempDirs.push(dir);
    const subDir = join(dir, 'folder');
    await mkdir(subDir);
    const validFile = join(dir, 'ok.png');
    await writeFile(validFile, PNG_SIG);
    const badFile = join(dir, 'notes.pdf');
    await writeFile(badFile, 'pdf');

    const streamUploadMediaFile = vi.fn(async (params) => ({
      item: makeAttachment('att_file', params.ext, params.sortOrder),
      connectionGen: params.connectionGen,
      instanceId: 'win#a1b2c3d4e5f6',
    }));

    const result = await uploadMediaFilePaths(
      { streamUploadMediaFile },
      [subDir, badFile, validFile],
      {
        ownerType: 'diary',
        ownerId: '2026-12-19',
        connectionGen: 1,
        expectedInstanceId: 'win#a1b2c3d4e5f6',
        startSortOrder: 0,
      },
    );

    expect(result.items).toHaveLength(1);
    expect(result.failures).toHaveLength(2);
    expect(result.failures[0]?.reason).toContain('不支持文件夹');
    expect(result.failures[1]?.reason).toContain('.pdf');
  });
});
