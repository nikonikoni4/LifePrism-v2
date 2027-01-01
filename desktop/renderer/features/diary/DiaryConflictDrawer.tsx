import React, { useEffect, useId, useRef, useState } from 'react';
import { AlertTriangle, X } from 'lucide-react';
import type {
  ConflictResolutionAction,
  DiaryConflictCopyDto,
  DiarySaveResponseDto,
  OccConflictDto,
} from '@bridge/types';
import { formatLocalDateTime } from '@renderer/shared/time';
import { normalizeLf } from './diaryStats';
import type { RecoveryDraftConflict } from './editorSession';

interface DiaryConflictDrawerProps {
  isOpen: boolean;
  dateKey: string;
  currentContentMd: string;
  occConflict: OccConflictDto | null;
  divergedEntry: DiarySaveResponseDto | null;
  recoveryConflict: RecoveryDraftConflict | null;
  conflictCopies: DiaryConflictCopyDto[];
  resolving: boolean;
  resolutionError: string | null;
  onClose: () => void;
  onResolveOcc: (action: 'use_mine' | 'use_latest' | 'append_latest') => void;
  onResolveRecoveryConflict: (
    action: 'overwrite_server' | 'append_to_server' | 'keep_server',
  ) => void;
  onResolveCopy: (copy: DiaryConflictCopyDto, action: ConflictResolutionAction) => void;
}

function VersionText({ title, text, note }: { title: string; text: string; note?: string }) {
  return (
    <section className="min-w-0 rounded-xl border border-[#DDD3BF] bg-[#F8F5EE] p-4">
      <div className="flex flex-wrap items-center justify-between gap-1 text-sm font-medium text-[#635746]">
        <h4>{title}</h4>
        {note && <span className="text-xs font-normal break-all">{note}</span>}
      </div>
      <pre
        tabIndex={0}
        aria-label={title}
        className="mt-2 max-h-64 overflow-y-auto whitespace-pre-wrap [overflow-wrap:anywhere] font-editorial text-sm leading-7"
      >
        {normalizeLf(text) || '（空正文）'}
      </pre>
    </section>
  );
}

interface ResolutionButtonProps {
  label: string;
  detail: string;
  confirm: string;
  destructive?: boolean;
  onConfirm: () => void;
}

// Keep the comparison mounted so cancelling returns to the same version and scroll position.
function ResolutionButton({ label, detail, confirm, destructive, onConfirm }: ResolutionButtonProps) {
  const prompt = useRef<HTMLDialogElement>(null);
  const detailId = useId();
  return (
    <>
      <button
        type="button"
        className={`rounded-lg border px-3 py-2 text-sm font-medium disabled:opacity-50 ${
          destructive
            ? 'border-[#E1C5BC] text-[#9E4732] hover:bg-[#F6EBE7]'
            : 'border-[#D4C7AF] text-[#59401D] hover:bg-[#F3EAD9]'
        }`}
        onClick={() => prompt.current?.showModal()}
      >
        {label}
      </button>
      <dialog
        ref={prompt}
        role="alertdialog"
        aria-label={label}
        aria-describedby={detailId}
        className="m-auto w-[min(25rem,90vw)] rounded-2xl bg-[#FAF8F3] p-5 text-[#2E2923] shadow-xl backdrop:bg-black/35"
        onCancel={(event) => event.stopPropagation()}
      >
        <h3 className="text-base font-semibold">{label}？</h3>
        <p id={detailId} className="mt-2 text-sm leading-6 text-[#665D53]">{detail}</p>
        <div className="mt-5 flex flex-wrap justify-end gap-2">
          <button
            type="button"
            className="rounded-lg border border-[#D4C7AF] px-4 py-2 text-sm hover:bg-[#F3EAD9]"
            onClick={() => prompt.current?.close()}
          >
            返回对照
          </button>
          <button
            type="button"
            className={`rounded-lg px-4 py-2 text-sm text-white ${destructive ? 'bg-[#9E4732]' : 'bg-[#765823]'}`}
            onClick={() => {
              prompt.current?.close();
              onConfirm();
            }}
          >
            {confirm}
          </button>
        </div>
      </dialog>
    </>
  );
}

export const DiaryConflictDrawer: React.FC<DiaryConflictDrawerProps> = ({
  isOpen,
  dateKey,
  currentContentMd,
  occConflict,
  divergedEntry,
  recoveryConflict,
  conflictCopies,
  resolving,
  resolutionError,
  onClose,
  onResolveOcc,
  onResolveRecoveryConflict,
  onResolveCopy,
}) => {
  const [selectedCopyId, setSelectedCopyId] = useState<string | null>(null);

  const dialogRef = useRef<HTMLDialogElement>(null);
  const activeCopy = conflictCopies.find((copy) => copy.id === selectedCopyId) ?? conflictCopies[0];
  const recoverExisting = recoveryConflict?.serverState === 'active';
  const remoteText = occConflict?.latest?.content_md ?? divergedEntry?.content_md ?? '';
  const remoteDeleted = occConflict?.current_state === 'deleted';

  useEffect(() => {
    if (!isOpen) return;
    const dialog = dialogRef.current!;
    dialog.showModal();
    const guard = (event: Event) => event.preventDefault();
    window.addEventListener('lifeprism-before-navigation', guard);
    return () => {
      window.removeEventListener('lifeprism-before-navigation', guard);
      dialog.close();
    };
  }, [isOpen]);

  if (!isOpen) return null;
  return (
    <dialog
      ref={dialogRef}
      aria-label="日记版本对照"
      className="m-auto w-[min(64rem,calc(100vw-2rem))] overflow-hidden rounded-2xl bg-[#FAF8F3] p-0 text-[#2E2923] shadow-2xl backdrop:bg-[#1E1A15]/50"
      onCancel={(event) => {
        event.preventDefault();
        if (!resolving) onClose();
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget && !resolving) onClose();
      }}
    >
      <div className="flex max-h-[88vh] flex-col">
        <header className="flex items-center justify-between border-b border-[#E4DCCB] bg-[#F3EFE6] px-5 py-3">
          <h2 className="flex items-center gap-2 font-editorial text-base font-semibold">
            <AlertTriangle className="h-4 w-4 text-[#9E4732]" />
            {dateKey} · 日记版本对照
          </h2>
          <button
            type="button"
            disabled={resolving}
            onClick={onClose}
            aria-label="关闭冲突对照"
            className="rounded-lg p-2 text-[#665D53] hover:bg-[#E7E0D1] disabled:opacity-50"
          >
            <X size={18} />
          </button>
        </header>
        {resolutionError && (
          <div role="alert" className="bg-[#F6EBE7] px-5 py-3 text-sm text-[#9E4732]">{resolutionError}</div>
        )}
        {resolving && <p role="status" className="px-5 pt-3 text-sm">正在保存…</p>}
        <div className="space-y-6 overflow-y-auto p-5">
          {recoveryConflict && (
            <fieldset disabled={resolving} className="min-w-0 space-y-3">
              <legend className="font-semibold">
                {recoverExisting ? '日记已有更新' : recoveryConflict.serverState === 'deleted' ? '原日记已删除' : '当天暂无日记'}
              </legend>
              <p className="text-sm text-[#665D53]">发现未保存的草稿。请核对内容，再决定如何恢复。</p>
              <div className="grid gap-3 md:grid-cols-2">
                <VersionText title="待恢复的草稿" text={currentContentMd} />
                {recoverExisting && <VersionText title="当前正文" text={recoveryConflict.serverContentMd} />}
              </div>
              <div className="flex flex-wrap gap-2">
                {recoverExisting && (
                  <ResolutionButton
                    label="将草稿追加到正文末尾" confirm="确认追加"
                    detail="保留当前正文，将草稿整段加在末尾。相同的段落会重复出现。"
                    onConfirm={() => onResolveRecoveryConflict('append_to_server')}
                  />
                )}
                <ResolutionButton
                  label={recoverExisting ? '用草稿替换正文' : '用草稿重新创建日记'}
                  detail={recoverExisting ? '保存草稿全文，替换当前日记的内容。' : '这一天将重新出现一篇日记，内容为这份草稿。'}
                  confirm={recoverExisting ? '确认替换' : '确认重新创建'}
                  destructive={recoverExisting}
                  onConfirm={() => onResolveRecoveryConflict('overwrite_server')}
                />
                <ResolutionButton
                  label="放弃恢复草稿" confirm="放弃草稿" destructive
                  detail="将移除这份未保存的草稿，日记保持现状。"
                  onConfirm={() => onResolveRecoveryConflict('keep_server')}
                />
              </div>
            </fieldset>
          )}

          {(occConflict || divergedEntry) && (
            <fieldset disabled={resolving} className="min-w-0 space-y-3">
              <legend className="font-semibold">{remoteDeleted ? '编辑期间日记已被删除' : '编辑期间日记有更新'}</legend>
              <p className="text-sm text-[#665D53]">自动保存已暂停，草稿仍在。请核对后选择要保留的内容。</p>
              <div className="grid gap-3 md:grid-cols-2">
                <VersionText title="正在编辑的草稿" text={currentContentMd} />
                {!remoteDeleted && <VersionText title="最新正文" text={remoteText} />}
              </div>
              <div className="flex flex-wrap gap-2">
                {!remoteDeleted && (
                  <ResolutionButton
                    label="将最新正文追加到草稿末尾" confirm="确认追加"
                    detail="将按草稿在前、最新正文在后的顺序保存。相同的段落会重复出现。"
                    onConfirm={() => onResolveOcc('append_latest')}
                  />
                )}
                <ResolutionButton
                  label={remoteDeleted ? '用草稿重新创建日记' : '用草稿替换最新正文'}
                  detail={remoteDeleted ? '这一天将重新出现一篇日记，内容为这份草稿。' : '保存草稿全文，替换当前日记的内容。'}
                  confirm={remoteDeleted ? '确认重新创建' : '确认替换'}
                  destructive={!remoteDeleted}
                  onConfirm={() => onResolveOcc('use_mine')}
                />
                <ResolutionButton
                  label={remoteDeleted ? '保持删除' : '保留最新正文'}
                  detail={remoteDeleted ? '将放弃正在编辑的草稿，原日记保持删除。' : '将放弃正在编辑的草稿，只保留最新正文。'}
                  confirm="放弃草稿" destructive
                  onConfirm={() => onResolveOcc('use_latest')}
                />
              </div>
            </fieldset>
          )}

          {activeCopy && (
            <fieldset disabled={resolving} className="min-w-0 space-y-3">
              <legend className="font-semibold">待处理的副本（{conflictCopies.length}）</legend>
              {conflictCopies.length > 1 && (
                <div className="flex flex-wrap gap-2">
                  {conflictCopies.map((copy, index) => (
                    <button
                      key={copy.id}
                      type="button"
                      aria-pressed={activeCopy.id === copy.id}
                      onClick={() => setSelectedCopyId(copy.id)}
                      className="rounded-lg border border-[#DDD3BF] px-3 py-2 text-sm break-all aria-pressed:bg-[#765823] aria-pressed:text-white"
                    >
                      副本 {index + 1} · {copy.source_device_label || copy.source_device}
                    </button>
                  ))}
                </div>
              )}
              <div className="grid gap-3 md:grid-cols-2">
                <VersionText title="当前正文" text={currentContentMd} />
                <VersionText
                  title="副本" text={activeCopy.content_md}
                  note={(activeCopy.source_device_label || activeCopy.source_device) + ' · ' + (formatLocalDateTime(activeCopy.source_updated_at, { seconds: true }) || activeCopy.source_updated_at)}
                />
              </div>
              <div className="flex flex-wrap gap-2" key={activeCopy.id}>
                <ResolutionButton
                  label="保留当前正文" confirm="确认保留"
                  detail="保留当前正文，不加入这份副本。副本将标记为已处理。"
                  onConfirm={() => onResolveCopy(activeCopy, 'keep_current')}
                />
                <ResolutionButton
                  label="将副本追加到正文末尾" confirm="确认追加"
                  detail="将副本全文加在当前正文后，标记为已处理。相同的段落会重复出现。"
                  onConfirm={() => onResolveCopy(activeCopy, 'append')}
                />
                <ResolutionButton
                  label="用副本替换正文" confirm="确认替换" destructive
                  detail="当前正文将被这份副本全文替换，副本将标记为已处理。"
                  onConfirm={() => onResolveCopy(activeCopy, 'overwrite')}
                />
              </div>
            </fieldset>
          )}
        </div>
      </div>
    </dialog>
  );
};
