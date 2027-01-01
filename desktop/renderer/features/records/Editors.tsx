import { useEffect, useRef, useState, type ReactNode, type RefObject } from 'react';
import {
  Archive, ArchiveRestore, ArrowUp, ArrowDown, ArrowUpRight, ClipboardPaste, Paperclip, X, Trash2,
} from 'lucide-react';
import { useQuery } from '@tanstack/react-query';
import type { RecordTypeDto, MediaAttachmentDto } from '@bridge/types';
import {
  MediaDropOverlay,
  MediaStrip,
  useDeleteMedia,
  useMediaIntake,
  usePickAndUploadMedia,
} from '@renderer/features/media';
import { valuesApi } from '@renderer/features/values';
import { commitmentsApi } from '@renderer/features/commitments';
import { dateTimeLocalInputToIso } from '@renderer/shared/time';
import { RecordText } from './RecordText';
import { MoreActions, TypeAppearance, TypeFields, TypeList } from './TypeControls';
import { errorText, localTime, type Change, type Item } from './model';

function Dialog({
  title,
  className = '',
  close,
  busy,
  error,
  notice,
  dialogRef,
  overlay,
  children,
}: {
  title: string;
  className?: string;
  close: () => void;
  busy: boolean;
  error: string;
  notice?: string | null;
  dialogRef?: RefObject<HTMLDialogElement | null>;
  overlay?: ReactNode;
  children: ReactNode;
}) {
  const internalRef = useRef<HTMLDialogElement>(null);
  const ref = dialogRef ?? internalRef;
  useEffect(() => {
    const el = ref.current!;
    el.showModal?.();
    return () => el.close?.();
  }, [ref]);
  return (
    <dialog
      ref={ref}
      className={`cr-dialog ${className}`}
      aria-label={title}
      onCancel={(e) => {
        e.preventDefault();
        if (!busy) close();
      }}
    >
      {overlay}
      <div className="cr-row cr-heading">
        <h2>{title}</h2>
        <button disabled={busy} onClick={close} aria-label="关闭">
          <X size={20} />
        </button>
      </div>
      {error && (
        <div role="alert" className="cr-error">
          {error}
        </div>
      )}
      {notice && (
        <div role="status" aria-live="polite" className="cr-notice">
          {notice}
        </div>
      )}
      <fieldset disabled={busy}>{children}</fieldset>
    </dialog>
  );
}

type Props = { types: RecordTypeDto[]; change: Change; close: () => void };
function newType(order: number): RecordTypeDto {
  return {
    id: crypto.randomUUID(),
    name: '',
    description: '',
    source_kind: 'manual',
    archived: false,
    sort_order: order,
    icon: 'NotebookPen',
    color: '#437765',
    fields: [],
    sync_seq: 0,
  };
}

export function TypeManager({
  types,
  change,
  close,
  initial,
  viewRecords,
}: Props & { initial?: RecordTypeDto; viewRecords: (id: string) => void }) {
  const [draft, setDraft] = useState(() => initial ?? newType(types.length));
  const [error, fail] = useState('');
  const [busy, wait] = useState(false);
  const [dirty, mark] = useState(false);
  const previous = types.find((t) => t.id === draft.id);
  const patch = (changes: Partial<RecordTypeDto>) => {
    setDraft({ ...draft, ...changes });
    mark(true);
  };
  const discard = () => !dirty || window.confirm('放弃未保存的类型修改？');
  const cancel = () => {
    if (discard()) close();
  };
  function selectType(next?: RecordTypeDto) {
    if ((next?.id ?? '') === (previous?.id ?? '') || !discard()) return;
    setDraft(next ?? newType(types.length));
    mark(false);
    fail('');
  }
  async function save(action: 'save' | 'archive' | 'restore' | 'delete') {
    const remove = action === 'delete';
    if (remove && !window.confirm(`删除「${previous?.name}」？有历史记录的类型请改用归档。`)) return;
    if (action === 'archive' || (action === 'restore' && dirty)) {
      const verb = action === 'archive' ? '归档' : '恢复';
      const prompt = `${dirty ? '保存修改并' : ''}${verb}「${draft.name}」？`;
      if (!window.confirm(prompt + (action === 'archive' ? '\n归档后，侧栏将隐藏该类型，历史记录仍可查看。' : ''))) return;
    }
    wait(true);
    fail('');
    try {
      const { id, sync_seq, source_kind: _source, ...data } = draft;
      if (!remove) {
        if (action === 'archive' || action === 'restore') data.archived = action === 'archive';
        const used = new Set(previous?.fields.map((f) => f.field_key));
        data.fields = data.fields.map((f) => {
          if (previous?.fields.some((p) => p.field_key === f.field_key)) return f;
          const ascii = f.display_name
            .trim()
            .toLowerCase()
            .replace(/[^a-z0-9]+/g, '_')
            .replace(/^_+|_+$/g, '')
            .slice(0, 48);
          const base =
            ascii.match(/^[a-z]/) && !['constructor', 'prototype'].includes(ascii) ? ascii : f.kind;
          let key = base;
          for (let n = 2; used.has(key); n++) key = base + '_' + n;
          used.add(key);
          return { ...f, field_key: key };
        });
        if (
          !Number.isInteger(data.sort_order) ||
          data.sort_order < 0 ||
          data.sort_order > 2147483647
        )
          throw new Error('排序需要填写非负整数。');
        if (!data.name.trim() || data.fields.some((f) => !f.display_name.trim()))
          throw new Error('请填写类型名称和字段名称。');
        if (data.fields.filter((f) => f.highlight).length > 2)
          throw new Error('最多选择两个重点字段。');
      }
      await change(
        id,
        sync_seq,
        remove ? { action: 'delete', collection: 'types' } : { action: 'type', data },
      );
      close();
    } catch (e) {
      fail(errorText(e));
    } finally {
      wait(false);
    }
  }
  return (
    <Dialog
      className="cr-type-dialog"
      title={draft.sync_seq ? '管理类型' : '新建类型'}
      busy={busy}
      error={error}
      close={cancel}
    >
      <div className="cr-type-workspace">
        <TypeList types={types} current={previous} select={selectType} />
        <div className="cr-type-form" key={draft.id}>
          <div className="cr-type-name">
            <label htmlFor="cr-type-name">类型名称</label>
            {draft.archived && (
              <>
                <small>已归档，历史记录已保留</small>
                <button onClick={() => { if (discard()) viewRecords(draft.id); }}>
                  查看记录 <ArrowUpRight size={16} />
                </button>
              </>
            )}
          </div>
          <input
            id="cr-type-name"
            autoFocus={!draft.sync_seq}
            placeholder="例如 阅读"
            maxLength={60}
            value={draft.name}
            onChange={(e) => patch({ name: e.target.value })}
          />
          <input
            aria-label="简短说明"
            placeholder="简短说明（可选）"
            maxLength={500}
            value={draft.description}
            onChange={(e) => patch({ description: e.target.value })}
          />
          <TypeFields
            fields={draft.fields}
            saved={previous?.fields ?? []}
            change={(fields) => patch({ fields })}
          />
          <TypeAppearance draft={draft} patch={patch} />
        </div>
      </div>
      <footer className="cr-type-footer">
        {previous && (
          <>
            <button
              className="cr-type-status"
              onClick={() => void save(draft.archived ? 'restore' : 'archive')}
            >
              {draft.archived ? <ArchiveRestore size={17} /> : <Archive size={17} />}
              {draft.archived ? '恢复类型' : '归档类型'}
            </button>
            <MoreActions label="更多" showLabel>
              <button className="cr-danger" onClick={() => void save('delete')}>
                <Trash2 size={16} /> 删除类型
              </button>
            </MoreActions>
          </>
        )}
        <button className="cr-tool cr-type-cancel" onClick={cancel}>取消</button>
        <button className="cr-tool cr-primary" onClick={() => void save('save')}>
          {busy ? '保存中…' : '保存'}
        </button>
      </footer>
    </Dialog>
  );
}

export function EntryEditor({
  types,
  change,
  close,
  item,
  initial,
  instance,
}: { item?: Item; initial: RecordTypeDto; instance: string } & Props) {
  const old = item?.entry;
  const [id] = useState(() => old?.id ?? crypto.randomUUID());
  const [type, select] = useState(initial);
  const [text, write] = useState(old?.content_md ?? '');
  const [originalTime] = useState(() => localTime(old ? new Date(old.occurred_at) : new Date()));
  const [when, setWhen] = useState(originalTime);
  const [snapshot, setSnapshot] = useState(old?.value_snapshot ?? '');
  const [fields, setFields] = useState<Record<string, string | number>>(old?.fields ?? {});
  const [removed, remove] = useState<string[]>([]);
  const [added, add] = useState<MediaAttachmentDto[]>([]);
  const [transcripts, setTranscripts] = useState<Record<string, string>>({});
  const [busy, wait] = useState(false);
  const [error, fail] = useState('');
  const [pasteNotice, setPasteNotice] = useState<string | null>(null);
  const dialogRef = useRef<HTMLDialogElement>(null);
  const canDelete = type.source_kind === 'manual' && item?.typeState !== 'missing';
  const readOnly = !canDelete || item?.typeState === 'deleted';
  const [preview, setPreview] = useState(!!old);
  const upload = usePickAndUploadMedia('custom_record', id);
  const cleanup = useDeleteMedia('custom_record', id, true);
  const [order, reorder] = useState<string[]>([]);
  const media = [...(item?.media ?? []), ...added]
    .filter((m) => !removed.includes(m.id))
    .sort(
      (a, b) =>
        (order.indexOf(a.id) < 0 ? order.length + a.sort_order : order.indexOf(a.id)) -
        (order.indexOf(b.id) < 0 ? order.length + b.sort_order : order.indexOf(b.id)),
    )
    .map((m, i) => ({ ...m, sort_order: i }));
  useEffect(() => {
    if (!pasteNotice) return;
    const timer = window.setTimeout(() => setPasteNotice(null), 2600);
    return () => window.clearTimeout(timer);
  }, [pasteNotice]);
  const intake = useMediaIntake({
    ownerType: 'custom_record',
    ownerId: id,
    enabled: !preview && !readOnly,
    disabled: busy || upload.isPending,
    scopeRef: dialogRef,
    getNextSortOrder: () => Math.max(-1, ...media.map((m) => m.sort_order)) + 1,
    onUploaded: (items) => {
      add((prev) => [...prev, ...items]);
    },
    onStatusNotice: (msg) => setPasteNotice(msg),
    onFailures: (msgs) => fail(msgs.join('、')),
  });
  function moveMedia(index: number, delta: number) {
    const ids = media.map((m) => m.id);
    ids.splice(index + delta, 0, ...ids.splice(index, 1));
    reorder(ids);
  }
  const options = useQuery({
    queryKey: ['records-snapshots', instance],
    enabled: !readOnly && !preview,
    queryFn: async () => {
      const [v, c] = await Promise.all([valuesApi.getUniverse(), commitmentsApi.list('active')]);
      return [
        ...v.values.map((x) => x.keyword + (x.essence ? ' · ' + x.essence : '')),
        ...c.items.map((x) => x.content),
      ];
    },
  });
  async function pick() {
    fail('');
    try {
      const result = await upload.mutateAsync(Math.max(-1, ...media.map((m) => m.sort_order)) + 1);
      if (!result.ok) throw new Error(result.detail);
      if (!result.cancelled) {
        add((prev) => [...prev, ...result.items]);
        fail(result.failures.map((f) => f.fileName + ' ' + f.reason).join('、'));
      }
    } catch (e) {
      fail(errorText(e));
    }
  }
  async function cancel() {
    const dirty =
      when !== originalTime ||
      added.length ||
      removed.length ||
      order.length ||
      Object.keys(transcripts).length ||
      text !== (old?.content_md ?? '') ||
      snapshot !== (old?.value_snapshot ?? '') ||
      JSON.stringify(fields) !== JSON.stringify(old?.fields ?? {});
    if (dirty && !window.confirm('放弃未保存的记录修改？')) return;
    wait(true);
    try {
      for (const m of added) await cleanup.mutateAsync(m.id);
      close();
    } catch (e) {
      fail(errorText(e));
    } finally {
      wait(false);
    }
  }
  async function save(deleting = false) {
    if (deleting && !window.confirm('确定删除这一条记录及其附件？')) return;
    wait(true);
    fail('');
    try {
      if (deleting) await change(id, old!.sync_seq, { action: 'delete', collection: 'entries' });
      else {
        if (!when) throw new Error('请填写发生时间。');
        const values: Record<string, string | number> = {};
        for (const field of type.fields) {
          const raw = fields[field.field_key];
          if (raw === undefined || !String(raw).trim()) continue;
          const value = field.kind === 'text' ? String(raw) : Number(raw);
          if (
            typeof value === 'number' &&
            (!Number.isFinite(value) || (field.kind === 'integer' && !Number.isSafeInteger(value)))
          )
            throw new Error('请检查「' + field.display_name + '」的数值。');
          values[field.field_key] = value;
        }
        if (!text.trim() && !Object.keys(values).length && !media.length)
          throw new Error('请填写正文、字段或添加媒体。');
        let occurred: string;
        if (old && when === localTime(new Date(old.occurred_at))) {
          occurred = old.occurred_at;
        } else {
          const parsedOccurred = dateTimeLocalInputToIso(when, { microsecondPrecision: true });
          if (!parsedOccurred) throw new Error('请检查发生时间格式。');
          occurred = parsedOccurred;
        }
        await change(id, old?.sync_seq ?? 0, {
          action: 'entry',
          data: {
            type_id: type.id,
            content_md: text,
            occurred_at: occurred,
            value_snapshot: snapshot,
            fields: values,
          },
          remove: removed,
          media_order: media.map((m) => m.id),
          transcripts: Object.fromEntries(
            Object.entries(transcripts).filter(([key]) => !removed.includes(key)),
          ),
        });
      }
      close();
    } catch (e) {
      fail(errorText(e));
    } finally {
      wait(false);
    }
  }
  return (
    <Dialog
      title={old ? (preview ? '记录详情' : '编辑记录') : '新建记录'}
      busy={busy || upload.isPending || intake.isPending}
      error={error}
      notice={pasteNotice}
      dialogRef={dialogRef}
      overlay={<MediaDropOverlay visible={intake.isDraggingFiles} variant="records" />}
      close={() => void cancel()}
    >
      {type.source_kind === 'external' && <p className="cr-imported">外部导入 · 只读</p>}
      <div className="cr-row">
        <label>
          记录类型
          <select
            disabled={!!old}
            value={type.id}
            onChange={(e) => {
              select(types.find((t) => t.id === e.target.value)!);
              setFields({});
            }}
          >
            {(old ? [type] : types.filter((t) => !t.archived)).map((t) => (
              <option value={t.id} key={t.id}>
                {t.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          发生时间
          <input
            type="datetime-local"
            disabled={preview}
            value={when}
            onChange={(e) => setWhen(e.target.value)}
          />
        </label>
      </div>
      {media.length > 0 && (
        <MediaStrip
          editable={false}
          ownerType="custom_record"
          ownerId={id}
          preloadedItems={media}
          compact
        />
      )}
      {!preview && (
        <>
          {media.map((m, i) => (
            <div className="cr-row" key={m.id}>
              附件 {i + 1} · {m.ext}
              {m.media_kind === 'audio' && (
                <input
                  aria-label="录音转写"
                  placeholder="录音转写（可选）"
                  value={transcripts[m.id] ?? m.transcript_text ?? ''}
                  onChange={(e) => setTranscripts({ ...transcripts, [m.id]: e.target.value })}
                />
              )}
              <button title="附件前移" disabled={i === 0} onClick={() => moveMedia(i, -1)}>
                <ArrowUp size={16} />
              </button>
              <button
                title="附件后移"
                disabled={i === media.length - 1}
                onClick={() => moveMedia(i, 1)}
              >
                <ArrowDown size={16} />
              </button>
              <button title="移除附件" onClick={() => remove([...removed, m.id])}>
                <Trash2 size={16} />
              </button>
            </div>
          ))}
          <div className="cr-media-tools">
            <button type="button" className="cr-tool" onClick={() => void pick()}>
              <Paperclip size={16} />
              {upload.isPending ? '正在添加…' : '添加图片、视频或音频'}
            </button>
            <button
              type="button"
              className="cr-tool"
              title="从剪贴板粘贴图片或媒体文件 (Ctrl+V)"
              onClick={() => void intake.pasteFromClipboard()}
            >
              <ClipboardPaste size={16} />
              {intake.isPending ? '正在粘贴…' : '粘贴剪贴板'}
            </button>
          </div>
        </>
      )}
      {(!preview || text) && (
        <RecordText
          typeName={type.name}
          label="正文"
          body
          readOnly={preview}
          value={text}
          onChange={write}
        />
      )}
      {type.fields
        .filter((f) => (!preview && f.active) || Object.hasOwn(fields, f.field_key))
        .map((f) =>
          f.kind === 'text' ? (
            <RecordText
              key={type.id + ':' + f.field_key}
              typeName={type.name}
              label={f.display_name}
              inactive={!f.active}
              readOnly={preview || !f.active}
              value={String(fields[f.field_key] ?? '')}
              onChange={(value) => setFields({ ...fields, [f.field_key]: value })}
            />
          ) : (
            <label key={f.field_key}>
              {f.display_name}
              {f.unit ? ' · ' + f.unit : ''}
              {!f.active ? '（已停用）' : ''}
              <input
                value={fields[f.field_key] ?? ''}
                readOnly={preview || !f.active}
                type="number"
                step={f.kind === 'integer' ? 1 : 'any'}
                onChange={(e) => setFields({ ...fields, [f.field_key]: e.target.value })}
              />
            </label>
          ),
        )}
      {!preview ? (
        <label>
          价值 / 承诺快照
          <select value={snapshot} onChange={(e) => setSnapshot(e.target.value)}>
            <option value="">不添加</option>
            {[...new Set([snapshot, ...(options.data ?? [])].filter(Boolean))].map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
          {options.isError && <small>暂时无法读取价值与承诺。</small>}
        </label>
      ) : (
        snapshot && <p className="cr-value">{snapshot}</p>
      )}
      {item?.typeState === 'missing' && <p>类型暂不可用，请完成同步后重新打开。</p>}
      <div className="cr-actions">
        {old && canDelete && (
          <button className="cr-danger" onClick={() => void save(true)}>删除记录</button>
        )}
        {readOnly ? (
          <button className="cr-tool" onClick={close}>返回</button>
        ) : preview ? (
          <button className="cr-tool cr-primary" onClick={() => setPreview(false)}>编辑记录</button>
        ) : (
          <button className="cr-tool cr-primary" onClick={() => void save()}>保存记录</button>
        )}
      </div>
    </Dialog>
  );
}
