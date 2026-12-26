import { randomUUID } from 'node:crypto';
import { stat } from 'node:fs/promises';
import { basename, extname } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  MEDIA_UPLOAD_AV_BYTES_MAX_BYTES,
  MEDIA_UPLOAD_IMAGE_MAX_BYTES,
} from '@bridge/schemas';
import type {
  MediaAttachmentDto,
  MediaKind,
  MediaOwnerType,
  MediaUploadBytesItemDto,
} from '@bridge/types';
import { LocalApiError, type LocalApiClient } from './localApiClient';

export interface MediaFormatRule {
  kind: MediaKind;
  mimeType: string;
  maxBytes: number;
}

export const IMAGE_MAX_BYTES = MEDIA_UPLOAD_IMAGE_MAX_BYTES;
export const AV_MAX_BYTES = 200 * 1024 * 1024;
export const BYTES_AV_MAX_BYTES = MEDIA_UPLOAD_AV_BYTES_MAX_BYTES;

export const SUPPORTED_MEDIA_EXTS: Record<string, MediaFormatRule> = {
  jpg: { kind: 'image', mimeType: 'image/jpeg', maxBytes: IMAGE_MAX_BYTES },
  jpeg: { kind: 'image', mimeType: 'image/jpeg', maxBytes: IMAGE_MAX_BYTES },
  png: { kind: 'image', mimeType: 'image/png', maxBytes: IMAGE_MAX_BYTES },
  webp: { kind: 'image', mimeType: 'image/webp', maxBytes: IMAGE_MAX_BYTES },
  gif: { kind: 'image', mimeType: 'image/gif', maxBytes: IMAGE_MAX_BYTES },
  avif: { kind: 'image', mimeType: 'image/avif', maxBytes: IMAGE_MAX_BYTES },
  mp4: { kind: 'video', mimeType: 'video/mp4', maxBytes: AV_MAX_BYTES },
  webm: { kind: 'video', mimeType: 'video/webm', maxBytes: AV_MAX_BYTES },
  m4a: { kind: 'audio', mimeType: 'audio/mp4', maxBytes: AV_MAX_BYTES },
  mp3: { kind: 'audio', mimeType: 'audio/mpeg', maxBytes: AV_MAX_BYTES },
  wav: { kind: 'audio', mimeType: 'audio/wav', maxBytes: AV_MAX_BYTES },
  ogg: { kind: 'audio', mimeType: 'audio/ogg', maxBytes: AV_MAX_BYTES },
  aac: { kind: 'audio', mimeType: 'audio/aac', maxBytes: AV_MAX_BYTES },
};

export interface DetectedByteMediaFormat {
  ext: string;
  kind: MediaKind;
  mimeType: string;
  maxBytes: number;
}

export interface ClipboardItemLike {
  readonly types: readonly string[];
  getType(type: string): Promise<Blob | unknown>;
}

export interface ClipboardReaderLike {
  read(): Promise<readonly ClipboardItemLike[]>;
}

export type ExtractedClipboardMedia =
  | { kind: 'empty' }
  | { kind: 'filePaths'; paths: string[] }
  | { kind: 'bytes'; items: MediaUploadBytesItemDto[] };

const CLIPBOARD_IMAGE_MIME_PRIORITY = [
  'image/gif',
  'image/webp',
  'image/avif',
  'image/jpeg',
  'image/png',
] as const;

const MIME_TO_DEFAULT_EXT: Record<string, string> = {
  'image/png': 'png',
  'image/jpeg': 'jpg',
  'image/webp': 'webp',
  'image/gif': 'gif',
  'image/avif': 'avif',
};

const MP4_VIDEO_BRANDS = new Set([
  'isom',
  'iso2',
  'iso5',
  'iso6',
  'mp41',
  'mp42',
  'avc1',
  'M4V ',
  'qt  ',
  'MSNV',
  'dash',
  'mp71',
]);

const M4A_AUDIO_BRANDS = new Set(['M4A ', 'M4B ']);

function sanitizeError(err: unknown, fallback: string): string {
  if (err instanceof LocalApiError) {
    return err.message;
  }
  return fallback;
}

function normalizeMime(raw: string | undefined): string {
  if (!raw) return '';
  return raw.split(';', 1)[0]?.trim().toLowerCase() ?? '';
}

function extractHintExt(fileName: string | undefined): string {
  if (!fileName) return '';
  return extname(fileName).replace(/^\./, '').toLowerCase();
}

function readAscii(bytes: Uint8Array, start: number, length: number): string {
  if (start < 0 || start + length > bytes.byteLength) return '';
  let out = '';
  for (let i = 0; i < length; i += 1) {
    out += String.fromCharCode(bytes[start + i] ?? 0);
  }
  return out;
}

function matchesPrefix(bytes: Uint8Array, signature: readonly number[], offset = 0): boolean {
  if (bytes.byteLength < offset + signature.length) return false;
  for (let i = 0; i < signature.length; i += 1) {
    if (bytes[offset + i] !== signature[i]) return false;
  }
  return true;
}

export function detectMediaFormatFromBytes(
  bytes: Uint8Array,
  hints?: { fileName?: string; mimeType?: string },
): DetectedByteMediaFormat | null {
  if (bytes.byteLength < 3) return null;
  const hintExt = extractHintExt(hints?.fileName);
  const hintMime = normalizeMime(hints?.mimeType);

  if (matchesPrefix(bytes, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) {
    return { ext: 'png', kind: 'image', mimeType: 'image/png', maxBytes: IMAGE_MAX_BYTES };
  }

  if (matchesPrefix(bytes, [0xff, 0xd8, 0xff])) {
    return {
      ext: hintExt === 'jpeg' ? 'jpeg' : 'jpg',
      kind: 'image',
      mimeType: 'image/jpeg',
      maxBytes: IMAGE_MAX_BYTES,
    };
  }

  const head6 = readAscii(bytes, 0, 6);
  if (head6 === 'GIF87a' || head6 === 'GIF89a') {
    return { ext: 'gif', kind: 'image', mimeType: 'image/gif', maxBytes: IMAGE_MAX_BYTES };
  }

  if (bytes.byteLength >= 12 && readAscii(bytes, 0, 4) === 'RIFF') {
    const riffKind = readAscii(bytes, 8, 4);
    if (riffKind === 'WEBP') {
      return { ext: 'webp', kind: 'image', mimeType: 'image/webp', maxBytes: IMAGE_MAX_BYTES };
    }
    if (riffKind === 'WAVE') {
      return { ext: 'wav', kind: 'audio', mimeType: 'audio/wav', maxBytes: BYTES_AV_MAX_BYTES };
    }
  }

  if (bytes.byteLength >= 4 && readAscii(bytes, 0, 4) === 'OggS') {
    return { ext: 'ogg', kind: 'audio', mimeType: 'audio/ogg', maxBytes: BYTES_AV_MAX_BYTES };
  }

  if (matchesPrefix(bytes, [0x1a, 0x45, 0xdf, 0xa3])) {
    return { ext: 'webm', kind: 'video', mimeType: 'video/webm', maxBytes: BYTES_AV_MAX_BYTES };
  }

  if (bytes.byteLength >= 12 && readAscii(bytes, 4, 4) === 'ftyp') {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const declaredBoxSize = view.getUint32(0, false);
    const boxEnd =
      declaredBoxSize >= 12 ? Math.min(declaredBoxSize, bytes.byteLength, 256) : Math.min(bytes.byteLength, 64);
    const majorBrand = readAscii(bytes, 8, 4);
    const brands = new Set<string>([majorBrand]);
    for (let offset = 16; offset + 4 <= boxEnd; offset += 4) {
      brands.add(readAscii(bytes, offset, 4));
    }

    if (
      brands.has('avif') ||
      brands.has('avis') ||
      (brands.has('mif1') && (hintExt === 'avif' || hintMime === 'image/avif'))
    ) {
      return { ext: 'avif', kind: 'image', mimeType: 'image/avif', maxBytes: IMAGE_MAX_BYTES };
    }

    const hasM4aBrand = [...brands].some((b) => M4A_AUDIO_BRANDS.has(b));
    const hasMp4Brand = [...brands].some((b) => MP4_VIDEO_BRANDS.has(b));
    const wantsM4a = hintExt === 'm4a' || hintMime === 'audio/mp4' || hintMime === 'audio/x-m4a';

    if (hasM4aBrand || (wantsM4a && hasMp4Brand)) {
      return { ext: 'm4a', kind: 'audio', mimeType: 'audio/mp4', maxBytes: BYTES_AV_MAX_BYTES };
    }
    if (hasMp4Brand) {
      return { ext: 'mp4', kind: 'video', mimeType: 'video/mp4', maxBytes: BYTES_AV_MAX_BYTES };
    }
  }

  if (readAscii(bytes, 0, 3) === 'ID3') {
    if (hintExt === 'aac' || hintMime === 'audio/aac') {
      return { ext: 'aac', kind: 'audio', mimeType: 'audio/aac', maxBytes: BYTES_AV_MAX_BYTES };
    }
    return { ext: 'mp3', kind: 'audio', mimeType: 'audio/mpeg', maxBytes: BYTES_AV_MAX_BYTES };
  }

  const b0 = bytes[0] ?? 0;
  const b1 = bytes[1] ?? 0;
  if (b0 === 0xff && (b1 & 0xf6) === 0xf0) {
    return { ext: 'aac', kind: 'audio', mimeType: 'audio/aac', maxBytes: BYTES_AV_MAX_BYTES };
  }
  if (b0 === 0xff && (b1 & 0xe6) === 0xe2 && (hintExt === 'mp3' || hintMime === 'audio/mpeg')) {
    return { ext: 'mp3', kind: 'audio', mimeType: 'audio/mpeg', maxBytes: BYTES_AV_MAX_BYTES };
  }

  return null;
}

export function parseUriListFilePaths(rawText: string): string[] {
  const seen = new Set<string>();
  const paths: string[] = [];
  for (const rawLine of rawText.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    try {
      const parsed = new URL(line);
      if (parsed.protocol !== 'file:') continue;
      const localPath = fileURLToPath(parsed);
      if (localPath && !seen.has(localPath)) {
        seen.add(localPath);
        paths.push(localPath);
      }
    } catch {
      // Ignore malformed URI entries
    }
  }
  return paths;
}

export function parseWindowsFileNameW(bytes: Uint8Array): string | null {
  if (bytes.byteLength < 2) return null;
  const decoded = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    .toString('utf16le')
    .replace(/\0+$/g, '')
    .trim();
  const firstEntry = decoded.split('\0')[0]?.trim() ?? '';
  return firstEntry.length > 0 ? firstEntry : null;
}

function isFileNameWFormat(typeName: string): boolean {
  const lower = typeName.toLowerCase();
  return (
    lower.startsWith('electron application/osclipboard') &&
    /format\s*=\s*"?filenamew"?/.test(lower)
  );
}

async function readBlobPayload(item: ClipboardItemLike, typeName: string): Promise<Blob | null> {
  try {
    const payload = await item.getType(typeName);
    if (payload instanceof Blob) {
      return payload;
    }
  } catch {
    // Ignore transient / unsupported clipboard type reads
  }
  return null;
}

export async function extractClipboardMediaEntries(
  reader: ClipboardReaderLike,
): Promise<ExtractedClipboardMedia> {
  const clipItems = await reader.read();
  const filePaths: string[] = [];
  const seenPaths = new Set<string>();

  for (const item of clipItems) {
    const uriListType = item.types.find((t) => normalizeMime(t) === 'text/uri-list');
    if (uriListType) {
      const blob = await readBlobPayload(item, uriListType);
      if (blob) {
        const parsed = parseUriListFilePaths(await blob.text());
        for (const p of parsed) {
          if (!seenPaths.has(p)) {
            seenPaths.add(p);
            filePaths.push(p);
          }
        }
      }
    }
  }

  if (filePaths.length === 0) {
    for (const item of clipItems) {
      const winFileType = item.types.find(isFileNameWFormat);
      if (!winFileType) continue;
      const blob = await readBlobPayload(item, winFileType);
      if (!blob) continue;
      const parsed = parseWindowsFileNameW(new Uint8Array(await blob.arrayBuffer()));
      if (parsed && !seenPaths.has(parsed)) {
        seenPaths.add(parsed);
        filePaths.push(parsed);
      }
    }
  }

  if (filePaths.length > 0) {
    return { kind: 'filePaths', paths: filePaths };
  }

  const imageItems: MediaUploadBytesItemDto[] = [];
  for (const item of clipItems) {
    let matchedType: string | undefined;
    let matchedMime: string | undefined;
    for (const candidate of CLIPBOARD_IMAGE_MIME_PRIORITY) {
      const found = item.types.find((t) => normalizeMime(t) === candidate);
      if (found) {
        matchedType = found;
        matchedMime = candidate;
        break;
      }
    }
    if (!matchedType || !matchedMime) continue;
    const blob = await readBlobPayload(item, matchedType);
    if (!blob) continue;
    const bytes = new Uint8Array(await blob.arrayBuffer());
    if (bytes.byteLength === 0) continue;
    const ext = MIME_TO_DEFAULT_EXT[matchedMime] ?? 'png';
    imageItems.push({
      fileName: `剪贴板图片.${ext}`,
      mimeType: matchedMime,
      bytes,
    });
  }

  if (imageItems.length > 0) {
    return { kind: 'bytes', items: imageItems };
  }

  return { kind: 'empty' };
}

export interface MediaBatchUploadParams {
  ownerType: MediaOwnerType;
  ownerId: string;
  connectionGen: number;
  expectedInstanceId?: string;
  startSortOrder?: number;
}

// Record editors publish their explicitly selected attachments with the record transaction.
function uploadIdentity(ownerType: MediaOwnerType) {
  return ownerType === 'custom_record'
    ? { staged: true }
    : { attachmentId: `att_${randomUUID().replace(/-/g, '')}` };
}

export interface MediaUploadBatchResult {
  items: MediaAttachmentDto[];
  failures: Array<{ fileName: string; reason: string }>;
  eventGen: number;
  eventInstanceId: string | null;
}

export async function uploadMediaFilePaths(
  apiClient: Pick<LocalApiClient, 'streamUploadMediaFile'>,
  filePaths: readonly string[],
  params: MediaBatchUploadParams,
): Promise<MediaUploadBatchResult> {
  const uploaded: MediaAttachmentDto[] = [];
  const failures: Array<{ fileName: string; reason: string }> = [];
  let sortOrder = params.startSortOrder ?? 0;
  let eventGen = params.connectionGen;
  let eventInstanceId: string | null = params.expectedInstanceId ?? null;

  for (const filePath of filePaths) {
    const fileName = basename(filePath) || filePath;
    try {
      const info = await stat(filePath);
      if (!info.isFile()) {
        failures.push({ fileName, reason: '不支持文件夹，请选择具体媒体文件' });
        continue;
      }
      const ext = extname(filePath).replace(/^\./, '').toLowerCase();
      const rule = SUPPORTED_MEDIA_EXTS[ext];
      if (!rule) {
        failures.push({ fileName, reason: `不支持的文件格式 (.${ext || '未知'})` });
        continue;
      }
      if (info.size === 0) {
        failures.push({ fileName, reason: '文件为空，跳过上传' });
        continue;
      }
      if (info.size > rule.maxBytes) {
        const limitMb = Math.round(rule.maxBytes / (1024 * 1024));
        failures.push({ fileName, reason: `超出当前单文件上限 (${limitMb} MB)` });
        continue;
      }
      const res = await apiClient.streamUploadMediaFile({
        filePath,
        ownerType: params.ownerType,
        ownerId: params.ownerId,
        mediaKind: rule.kind,
        ext,
        mimeType: rule.mimeType,
        sortOrder,
        connectionGen: params.connectionGen,
        expectedInstanceId: params.expectedInstanceId,
        ...uploadIdentity(params.ownerType),
      });
      uploaded.push(res.item);
      eventGen = res.connectionGen;
      eventInstanceId = res.instanceId;
      sortOrder += 1;
    } catch (err) {
      failures.push({
        fileName,
        reason: sanitizeError(err, '上传失败，请稍后重试'),
      });
    }
  }

  return { items: uploaded, failures, eventGen, eventInstanceId };
}

export async function uploadMediaByteItems(
  apiClient: Pick<LocalApiClient, 'uploadMediaBuffer'>,
  items: readonly MediaUploadBytesItemDto[],
  params: MediaBatchUploadParams,
): Promise<MediaUploadBatchResult> {
  const uploaded: MediaAttachmentDto[] = [];
  const failures: Array<{ fileName: string; reason: string }> = [];
  let sortOrder = params.startSortOrder ?? 0;
  let eventGen = params.connectionGen;
  let eventInstanceId: string | null = params.expectedInstanceId ?? null;

  for (const item of items) {
    const fileName = item.fileName.trim() || '未命名媒体';
    if (item.bytes.byteLength === 0) {
      failures.push({ fileName, reason: '文件为空，跳过上传' });
      continue;
    }

    const detected = detectMediaFormatFromBytes(item.bytes, {
      fileName,
      mimeType: item.mimeType,
    });
    if (!detected) {
      const ext = extractHintExt(fileName);
      failures.push({
        fileName,
        reason: ext ? `不支持的文件格式或内容不匹配 (.${ext})` : '不支持的文件格式或文件内容已损坏',
      });
      continue;
    }

    if (item.bytes.byteLength > detected.maxBytes) {
      const limitMb = Math.round(detected.maxBytes / (1024 * 1024));
      failures.push({
        fileName,
        reason:
          detected.kind === 'image'
            ? `超出当前单文件上限 (${limitMb} MB)`
            : `超出粘贴/拖拽音视频上限 (${limitMb} MB)，请点击「添加媒体」选择导入`,
      });
      continue;
    }

    try {
      const res = await apiClient.uploadMediaBuffer({
        bytes: item.bytes,
        ownerType: params.ownerType,
        ownerId: params.ownerId,
        mediaKind: detected.kind,
        ext: detected.ext,
        mimeType: detected.mimeType,
        sortOrder,
        connectionGen: params.connectionGen,
        expectedInstanceId: params.expectedInstanceId,
        ...uploadIdentity(params.ownerType),
      });
      uploaded.push(res.item);
      eventGen = res.connectionGen;
      eventInstanceId = res.instanceId;
      sortOrder += 1;
    } catch (err) {
      failures.push({
        fileName,
        reason: sanitizeError(err, '上传失败，请稍后重试'),
      });
    }
  }

  return { items: uploaded, failures, eventGen, eventInstanceId };
}
