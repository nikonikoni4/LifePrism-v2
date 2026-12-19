import {
  MEDIA_UPLOAD_AV_BYTES_MAX_BYTES,
  MEDIA_UPLOAD_BYTES_MAX_FILES,
  MEDIA_UPLOAD_IMAGE_MAX_BYTES,
} from '@bridge/schemas';
import type { MediaAttachmentDto, MediaUploadBytesItemDto } from '@bridge/types';

const TEXT_INPUT_TYPES = new Set([
  '',
  'text',
  'search',
  'url',
  'tel',
  'email',
  'password',
  'number',
  'date',
  'datetime-local',
  'time',
  'month',
  'week',
]);

const IMAGE_EXTS = new Set(['png', 'jpg', 'jpeg', 'webp', 'gif', 'avif']);
const AV_EXTS = new Set(['mp4', 'webm', 'm4a', 'mp3', 'wav', 'ogg', 'aac']);

const MIME_TO_EXT: Record<string, string> = {
  'image/png': 'png',
  'image/jpeg': 'jpg',
  'image/webp': 'webp',
  'image/gif': 'gif',
  'image/avif': 'avif',
  'video/mp4': 'mp4',
  'video/webm': 'webm',
  'audio/mp4': 'm4a',
  'audio/x-m4a': 'm4a',
  'audio/mpeg': 'mp3',
  'audio/wav': 'wav',
  'audio/ogg': 'ogg',
  'audio/aac': 'aac',
};

export function isTextEditableElement(el: Element | null): boolean {
  if (!el) return false;
  if (el instanceof HTMLTextAreaElement) return !el.readOnly && !el.disabled;
  if (el instanceof HTMLInputElement) {
    if (el.readOnly || el.disabled) return false;
    return TEXT_INPUT_TYPES.has((el.type || '').toLowerCase());
  }
  return (el as HTMLElement).isContentEditable === true;
}

export function isEventInActiveMediaScope(
  target: EventTarget | null,
  scopeEl: HTMLElement | null,
): boolean {
  const active = (target instanceof Element ? target : null) ?? document.activeElement;

  if (active?.closest('[data-media-paste-ignore="true"]')) {
    return false;
  }

  // Any visible ARIA modal dialog (Lightbox, ConflictDrawer, LexiconManagerModal, Fullscreen Chat) blocks paste.
  const openAriaModals = Array.from(
    document.querySelectorAll('[role="dialog"][aria-modal="true"]'),
  ).filter((el) => !el.closest('[hidden]'));
  if (openAriaModals.length > 0) {
    return false;
  }

  // Native <dialog open> is allowed only if it is our own scope (EntryEditor) or an explicitly allowed child (ExpandableText).
  const openDialogs = Array.from(document.querySelectorAll('dialog[open]'));
  const hasBlockingDialog = openDialogs.some((dlg) => {
    if (!scopeEl) return true;
    if (dlg === scopeEl || dlg.contains(scopeEl)) return false;
    if (scopeEl.contains(dlg) && dlg.getAttribute('data-media-paste-allow') === 'true') {
      return false;
    }
    return true;
  });
  if (hasBlockingDialog) {
    return false;
  }

  // If focus sits inside another text input outside our scope, never steal its paste event.
  if (scopeEl && active && active !== document.body && active !== document.documentElement) {
    if (!scopeEl.contains(active) && isTextEditableElement(active)) {
      return false;
    }
  }

  return true;
}

export type PasteMediaDecision =
  | { action: 'ignore' }
  | { action: 'uploadFiles'; files: File[] };

function extractClipboardFiles(clipboardData: DataTransfer): File[] {
  const fromFiles = Array.from(clipboardData.files ?? []);
  if (fromFiles.length > 0) return fromFiles;
  const fromItems: File[] = [];
  for (const item of Array.from(clipboardData.items ?? [])) {
    if (item.kind === 'file') {
      const f = item.getAsFile();
      if (f) fromItems.push(f);
    }
  }
  return fromItems;
}

export function decideClipboardPaste(
  clipboardData: DataTransfer | null,
  targetIsTextEditable: boolean,
): PasteMediaDecision {
  if (!clipboardData) return { action: 'ignore' };
  const files = extractClipboardFiles(clipboardData);
  if (files.length === 0) {
    return { action: 'ignore' };
  }

  // Disambiguate rich mixed clipboard (e.g. Excel cells / Word text+image):
  // when pasting inside a text editor, preserve text pasting; users can still click "粘贴剪贴板" to force image import.
  const plainText = clipboardData.getData('text/plain') ?? '';
  if (targetIsTextEditable && plainText.trim().length > 0) {
    return { action: 'ignore' };
  }

  return { action: 'uploadFiles', files };
}

export function hasDraggedFiles(dataTransfer: DataTransfer | null): boolean {
  if (!dataTransfer) return false;
  const types = Array.from(dataTransfer.types ?? []);
  return types.includes('Files');
}

function getLowerExt(fileName: string): string {
  const idx = fileName.lastIndexOf('.');
  if (idx < 0 || idx === fileName.length - 1) return '';
  return fileName.slice(idx + 1).toLowerCase();
}

function normalizeMime(raw: string | undefined): string {
  if (!raw) return '';
  return raw.split(';', 1)[0]?.trim().toLowerCase() ?? '';
}

function fallbackFileName(file: File, index: number, source: 'clipboard' | 'drop'): string {
  const trimmed = file.name?.trim();
  if (trimmed) return trimmed;
  const ext = MIME_TO_EXT[normalizeMime(file.type)] ?? 'png';
  const base = source === 'clipboard' ? '剪贴板图片' : '拖入媒体';
  return index === 0 ? `${base}.${ext}` : `${base}-${index + 1}.${ext}`;
}

export interface PreparedFileBytesBatch {
  validItems: MediaUploadBytesItemDto[];
  preFailures: Array<{ fileName: string; reason: string }>;
  oversizedSingleAvCandidate: boolean;
}

export async function readFilesForMediaUpload(
  files: readonly File[],
  source: 'clipboard' | 'drop',
): Promise<PreparedFileBytesBatch> {
  const validItems: MediaUploadBytesItemDto[] = [];
  const preFailures: Array<{ fileName: string; reason: string }> = [];
  let oversizedSingleAvCandidate = false;

  const capped = files.slice(0, MEDIA_UPLOAD_BYTES_MAX_FILES);
  if (files.length > MEDIA_UPLOAD_BYTES_MAX_FILES) {
    preFailures.push({
      fileName: '批量媒体',
      reason: `单次最多${source === 'clipboard' ? '粘贴' : '拖入'} ${MEDIA_UPLOAD_BYTES_MAX_FILES} 个文件，已跳过多余的 ${files.length - MEDIA_UPLOAD_BYTES_MAX_FILES} 个文件`,
    });
  }

  for (let i = 0; i < capped.length; i += 1) {
    const file = capped[i];
    if (!file) continue;
    const fileName = fallbackFileName(file, i, source);
    const mime = normalizeMime(file.type);
    const ext = getLowerExt(fileName);

    if (file.size === 0) {
      preFailures.push({ fileName, reason: '文件为空，跳过上传' });
      continue;
    }

    const isImage = mime.startsWith('image/') || IMAGE_EXTS.has(ext);
    const isAv = mime.startsWith('video/') || mime.startsWith('audio/') || AV_EXTS.has(ext);
    const hasExplicitTypeHint = Boolean(mime || ext);

    if (hasExplicitTypeHint && !isImage && !isAv) {
      preFailures.push({
        fileName,
        reason: ext ? `不支持的文件格式 (.${ext})` : '不支持的文件格式',
      });
      continue;
    }

    const limitBytes = isAv ? MEDIA_UPLOAD_AV_BYTES_MAX_BYTES : MEDIA_UPLOAD_IMAGE_MAX_BYTES;
    if (file.size > limitBytes) {
      const limitMb = Math.round(limitBytes / (1024 * 1024));
      if (isAv && files.length === 1 && source === 'clipboard') {
        oversizedSingleAvCandidate = true;
      }
      preFailures.push({
        fileName,
        reason: isAv
          ? `超出粘贴/拖拽音视频上限 (${limitMb} MB)，请点击「添加媒体」选择导入`
          : `超出当前单文件上限 (${limitMb} MB)`,
      });
      continue;
    }

    try {
      const buffer =
        typeof file.arrayBuffer === 'function'
          ? await file.arrayBuffer()
          : await new Response(file).arrayBuffer();
      validItems.push({
        fileName,
        mimeType: mime || undefined,
        bytes: new Uint8Array(buffer),
      });
    } catch {
      preFailures.push({ fileName, reason: '读取文件失败，请重试' });
    }
  }

  return { validItems, preFailures, oversizedSingleAvCandidate };
}

export function formatMediaAddedNotice(
  items: readonly MediaAttachmentDto[],
  source: 'clipboard' | 'drop',
): string {
  const verb = source === 'clipboard' ? '已从剪贴板添加' : '已拖入添加';
  const allImages = items.every((x) => x.media_kind === 'image');
  if (allImages) {
    return `${verb} ${items.length} 张图片`;
  }
  return `${verb} ${items.length} 个媒体附件`;
}
