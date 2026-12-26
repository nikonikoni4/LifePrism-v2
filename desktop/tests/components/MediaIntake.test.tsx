import React, { useRef, useState } from 'react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { DesktopBridgeApi, MediaAttachmentDto, RecordTypeDto } from '@bridge/types';
import { MediaDropOverlay, MediaStrip } from '@renderer/features/media';
import { EntryEditor } from '@renderer/features/records/Editors';
import { useBackendStatusStore } from '@renderer/platform/backendStore';

vi.mock('@renderer/features/values', () => ({
  valuesApi: { getUniverse: async () => ({ values: [] }) },
}));
vi.mock('@renderer/features/commitments', () => ({
  commitmentsApi: { list: async () => ({ items: [] }) },
}));

const PNG_BYTES = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00]);

function makeAttachment(id: string, ownerType: 'diary' | 'custom_record' = 'diary'): MediaAttachmentDto {
  return {
    id,
    owner_type: ownerType,
    owner_id: ownerType === 'diary' ? '2026-12-19' : 'rec-1',
    sha256: 'a'.repeat(64),
    media_kind: 'image',
    ext: 'png',
    mime_type: 'image/png',
    size_bytes: PNG_BYTES.byteLength,
    sort_order: 0,
    transcript_text: null,
    created_at: '2026-12-19T12:00:00.000000Z',
    updated_at: '2026-12-19T12:00:00.000000Z',
    updated_by: 'win#a1b2c3d4e5f6',
    deleted_at: null,
    sync_seq: 1,
  };
}

function createPasteEvent(options: { files?: File[]; text?: string }): ClipboardEvent {
  const event = new Event('paste', { bubbles: true, cancelable: true }) as ClipboardEvent;
  const files = options.files ?? [];
  const text = options.text ?? '';
  Object.defineProperty(event, 'clipboardData', {
    value: {
      files,
      items: files.map((file) => ({ kind: 'file', type: file.type, getAsFile: () => file })),
      types: [...(files.length ? ['Files'] : []), ...(text ? ['text/plain'] : [])],
      getData: (mime: string) => (mime === 'text/plain' ? text : ''),
    },
  });
  return event;
}

function createDragEvent(type: 'dragenter' | 'dragover' | 'dragleave' | 'drop', files: File[]): DragEvent {
  const event = new Event(type, { bubbles: true, cancelable: true }) as DragEvent;
  Object.defineProperty(event, 'dataTransfer', {
    value: {
      files,
      types: ['Files'],
      dropEffect: 'none',
    },
  });
  return event;
}

function Harness({
  withModal = false,
  withHiddenChat = false,
}: {
  withModal?: boolean;
  withHiddenChat?: boolean;
}) {
  const scopeRef = useRef<HTMLDivElement | null>(null);
  const [dragging, setDragging] = useState(false);
  return (
    <div>
      <div ref={scopeRef} className="relative" data-testid="editor-scope">
        <MediaDropOverlay visible={dragging} />
        <MediaStrip
          ownerType="diary"
          ownerId="2026-12-19"
          editable={true}
          intakeScopeRef={scopeRef}
          onDraggingFilesChange={setDragging}
        />
        <textarea aria-label="正文输入" />
      </div>
      <section data-media-paste-ignore="true">
        <textarea aria-label="聊天输入" />
      </section>
      {withModal && <div role="dialog" aria-modal="true" aria-label="弹窗" />}
      {withHiddenChat && <section role="dialog" aria-modal="true" hidden />}
    </div>
  );
}

const recordType: RecordTypeDto = {
  id: 'read',
  name: '阅读',
  description: '',
  archived: false,
  source_kind: 'manual',
  sort_order: 0,
  icon: 'BookOpen',
  color: '#946842',
  sync_seq: 1,
  fields: [],
};

describe('Media clipboard paste, button, and drag-drop intake', () => {
  const uploadFromClipboard = vi.fn();
  const uploadBytes = vi.fn();
  const deleteMedia = vi.fn();
  const listMedia = vi.fn(async () => [] as MediaAttachmentDto[]);

  beforeEach(() => {
    uploadFromClipboard.mockReset();
    uploadBytes.mockReset();
    deleteMedia.mockReset();
    listMedia.mockReset();
    listMedia.mockResolvedValue([]);
    deleteMedia.mockResolvedValue({ id: 'att_pasted', deleted: true });

    window.lifeprism = {
      media: {
        list: listMedia,
        pickAndUpload: vi.fn(async () => ({ ok: true as const, cancelled: true as const, items: [] as [] })),
        uploadFromClipboard,
        uploadBytes,
        delete: deleteMedia,
        updateSortOrder: vi.fn(),
        updateTranscript: vi.fn(),
      },
    } as unknown as DesktopBridgeApi;

    useBackendStatusStore.getState().setStatus({
      state: 'ready',
      connectionGen: 2,
      instanceId: 'win#a1b2c3d4e5f6',
      mirrorEnabled: true,
      syncEnabled: false,
      errorCode: null,
      errorDetail: null,
    });
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  function renderWithQuery(ui: React.ReactElement) {
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    return render(<QueryClientProvider client={qc}>{ui}</QueryClientProvider>);
  }

  it('uploads from system clipboard on button click and shows empty notice when clipboard has no media', async () => {
    uploadFromClipboard.mockResolvedValueOnce({
      ok: true,
      empty: true,
      items: [],
      failures: [],
    });
    renderWithQuery(<Harness />);

    const pasteBtn = await screen.findByRole('button', { name: '粘贴剪贴板' });
    fireEvent.click(pasteBtn);
    await screen.findByText('剪贴板中没有可导入的图片或媒体文件');

    uploadFromClipboard.mockResolvedValueOnce({
      ok: true,
      empty: false,
      items: [makeAttachment('att_1')],
      failures: [],
    });
    fireEvent.click(pasteBtn);
    await screen.findByText('已从剪贴板添加 1 张图片');
    expect(uploadFromClipboard).toHaveBeenCalledTimes(2);
  });

  it('intercepts pure screenshot Ctrl+V inside textarea, but preserves mixed text+image paste for text editors', async () => {
    uploadBytes.mockResolvedValue({
      ok: true,
      empty: false,
      items: [makeAttachment('att_shot')],
      failures: [],
    });
    renderWithQuery(<Harness />);
    await screen.findByRole('button', { name: '粘贴剪贴板' });

    const textarea = screen.getByLabelText('正文输入');
    textarea.focus();

    // 1. Mixed clipboard (e.g. Excel cell with both plain text and bitmap) -> must NOT hijack textarea paste!
    const mixedFile = new File([PNG_BYTES], 'image.png', { type: 'image/png' });
    const mixedEvent = createPasteEvent({ files: [mixedFile], text: '表格数据 123' });
    fireEvent(textarea, mixedEvent);
    expect(mixedEvent.defaultPrevented).toBe(false);
    expect(uploadBytes).not.toHaveBeenCalled();

    // 2. Pure screenshot (image only, no plain text) -> intercepts and uploads via media.uploadBytes!
    const shotFile = new File([PNG_BYTES], '', { type: 'image/png' });
    const shotEvent = createPasteEvent({ files: [shotFile], text: '' });
    fireEvent(textarea, shotEvent);
    expect(shotEvent.defaultPrevented).toBe(true);

    await screen.findByText('已从剪贴板添加 1 张图片');
    expect(uploadBytes).toHaveBeenCalledWith(
      expect.objectContaining({
        ownerType: 'diary',
        ownerId: '2026-12-19',
        connectionGen: 2,
        items: [
          expect.objectContaining({
            fileName: '剪贴板图片.png',
            mimeType: 'image/png',
          }),
        ],
      }),
    );
  });

  it('respects isolation guards (ChatPanel & open ARIA modals block paste, hidden modals do not)', async () => {
    uploadBytes.mockResolvedValue({
      ok: true,
      empty: false,
      items: [makeAttachment('att_ok')],
      failures: [],
    });

    // Open visible ARIA modal -> blocked.
    const { rerender } = renderWithQuery(<Harness withModal />);
    await screen.findByRole('button', { name: '粘贴剪贴板' });
    const shot = new File([PNG_BYTES], 'shot.png', { type: 'image/png' });
    const blockedModalEvent = createPasteEvent({ files: [shot] });
    fireEvent(window, blockedModalEvent);
    expect(blockedModalEvent.defaultPrevented).toBe(false);
    expect(uploadBytes).not.toHaveBeenCalled();

    // Focus inside ChatPanel ([data-media-paste-ignore="true"]) -> blocked.
    const qc = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    rerender(
      <QueryClientProvider client={qc}>
        <Harness withHiddenChat />
      </QueryClientProvider>,
    );
    await screen.findByRole('button', { name: '粘贴剪贴板' });
    const chatInput = screen.getByLabelText('聊天输入');
    chatInput.focus();
    const chatPaste = createPasteEvent({ files: [shot] });
    fireEvent(chatInput, chatPaste);
    expect(chatPaste.defaultPrevented).toBe(false);
    expect(uploadBytes).not.toHaveBeenCalled();

    // Hidden ChatPanel (closed in narrow overlay layout) must NOT block diary paste!
    const editorInput = screen.getByLabelText('正文输入');
    editorInput.focus();
    const allowedPaste = createPasteEvent({ files: [shot] });
    fireEvent(editorInput, allowedPaste);
    expect(allowedPaste.defaultPrevented).toBe(true);
    await waitFor(() => expect(uploadBytes).toHaveBeenCalledTimes(1));
  });

  it('shows drag-drop overlay and uploads dropped image files', async () => {
    uploadBytes.mockResolvedValue({
      ok: true,
      empty: false,
      items: [makeAttachment('att_drop')],
      failures: [],
    });
    renderWithQuery(<Harness />);
    await screen.findByRole('button', { name: '粘贴剪贴板' });

    const scope = screen.getByTestId('editor-scope');
    const file = new File([PNG_BYTES], 'photo.png', { type: 'image/png' });

    fireEvent(scope, createDragEvent('dragenter', [file]));
    await screen.findByTestId('media-drop-overlay');

    fireEvent(scope, createDragEvent('drop', [file]));
    await screen.findByText('已拖入添加 1 张图片');
    expect(screen.queryByTestId('media-drop-overlay')).toBeNull();
    expect(uploadBytes).toHaveBeenCalledWith(
      expect.objectContaining({
        items: [expect.objectContaining({ fileName: 'photo.png' })],
      }),
    );
  });

  it('discards only staged attachments when cancelling a pasted custom record image', async () => {
    uploadFromClipboard.mockResolvedValue({
      ok: true,
      empty: false,
      items: [makeAttachment('att_pasted', 'custom_record')],
      failures: [],
    });
    vi.spyOn(window, 'confirm').mockReturnValue(true);

    const change = vi.fn().mockResolvedValue(undefined);
    const close = vi.fn();
    renderWithQuery(
      <EntryEditor
        types={[recordType]}
        initial={recordType}
        instance="win#a1b2c3d4e5f6"
        change={change}
        close={close}
      />,
    );
    screen.getByRole('dialog', { hidden: true }).setAttribute('open', '');

    fireEvent.click(screen.getByRole('button', { name: '粘贴剪贴板' }));
    await screen.findByText('已从剪贴板添加 1 张图片');
    expect(screen.getByText(/附件 1 · png/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: '关闭' }));
    await waitFor(() => expect(close).toHaveBeenCalledOnce());
    expect(deleteMedia).toHaveBeenCalledOnce();
    expect(deleteMedia).toHaveBeenCalledWith('att_pasted', 2, 'win#a1b2c3d4e5f6', true);
    expect(change).not.toHaveBeenCalled();
  });
});
