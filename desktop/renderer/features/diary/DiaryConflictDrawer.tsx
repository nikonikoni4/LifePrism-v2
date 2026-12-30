import React, { useEffect, useState } from 'react';
import { AlertTriangle, Check, X } from 'lucide-react';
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

  useEffect(() => {
    if (!isOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !resolving) {
        onClose();
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, [isOpen, onClose, resolving]);

  if (!isOpen) return null;

  const activeCopy =
    conflictCopies.find((c) => c.id === selectedCopyId) ?? conflictCopies[0] ?? null;
  const remoteText =
    occConflict?.latest?.content_md ?? divergedEntry?.content_md ?? '';

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label="日记并发冲突对照"
      className="fixed inset-0 z-50 flex items-center justify-center bg-[#1E1A15]/60 backdrop-blur-xs p-4 sm:p-6"
      onClick={(e) => {
        if (e.target === e.currentTarget && !resolving) onClose();
      }}
    >
      <div className="max-w-5xl w-full max-h-[88vh] flex flex-col rounded-xl bg-[#FAF8F3] border border-[#DDD4C2] shadow-2xl overflow-hidden text-[#2E2923]">
        <header className="flex items-center justify-between px-5 py-3.5 border-b border-[#E4DCCB] bg-[#F3EFE6]">
          <div className="flex items-center gap-2">
            <AlertTriangle className="w-4 h-4 text-[#9E4732]" />
            <h2 className="font-editorial text-base font-medium">
              {dateKey} · 并发版本与冲突副本对照
            </h2>
          </div>
          <button
            type="button"
            disabled={resolving}
            onClick={onClose}
            aria-label="关闭冲突对照"
            className="p-1.5 rounded text-[#6B6358] hover:text-[#2E2923] hover:bg-[#E7E0D1] cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </header>

        <div className="flex-1 overflow-y-auto p-5 space-y-6">
          {resolutionError && (
            <div className="text-xs text-[#9E4732] bg-[#F6EBE7] border border-[#E2C2B9] rounded-lg px-4 py-2.5">
              {resolutionError}
            </div>
          )}

          {/* Section 0: Stale Recovery Draft Baseline Conflict (P0-01) */}
          {recoveryConflict && (
            <section className="space-y-3 pb-5 border-b border-[#E4DCCB]">
              <div>
                <h3 className="text-sm font-semibold text-[#9E4732]">
                  {recoveryConflict.serverState === 'deleted'
                    ? '本地应急草稿原日记已被删除（需明确确认是否重新创建）'
                    : '本地应急草稿基于旧版本，服务器已更新至更高版本'}
                </h3>
                <p className="text-xs text-[#665D53] mt-1">
                  草稿原基线：{recoveryConflict.draft.baseState} / sync_seq=
                  {recoveryConflict.draft.baseSyncSeq}；当前数据库：
                  {recoveryConflict.serverState} / sync_seq={recoveryConflict.serverSyncSeq}
                  。已禁止自动覆盖，请选择明确处理方式。
                </p>
              </div>

              <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                  <div className="text-xs font-medium text-[#7A6B56]">待恢复的应急草稿</div>
                  <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-60 overflow-y-auto text-[#2E2923]">
                    {normalizeLf(currentContentMd) || '（空正文）'}
                  </pre>
                </div>
                <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                  <div className="text-xs font-medium text-[#7A6B56]">
                    当前数据库版本（{recoveryConflict.serverState} / sync_seq=
                    {recoveryConflict.serverSyncSeq}）
                  </div>
                  <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-60 overflow-y-auto text-[#2E2923]">
                    {recoveryConflict.serverState === 'deleted'
                      ? '（该日日记当前处于已删除状态）'
                      : normalizeLf(recoveryConflict.serverContentMd) || '（空正文）'}
                  </pre>
                </div>
              </div>

              <div className="flex flex-wrap items-center gap-2 pt-1">
                <button
                  type="button"
                  disabled={resolving}
                  onClick={() => onResolveRecoveryConflict('keep_server')}
                  className="text-xs px-3.5 py-2 rounded border border-[#D4C7AF] bg-[#FAF8F3] text-[#2E2923] hover:bg-[#EFE9DC] cursor-pointer disabled:opacity-50"
                >
                  保留当前数据库状态（放弃恢复草稿）
                </button>
                {recoveryConflict.serverState === 'active' && (
                  <button
                    type="button"
                    disabled={resolving}
                    onClick={() => onResolveRecoveryConflict('append_to_server')}
                    className="text-xs px-3.5 py-2 rounded border border-[#C6B18D] bg-[#F3EAD9] text-[#5F4520] hover:bg-[#EAE0CB] cursor-pointer disabled:opacity-50"
                  >
                    将恢复草稿追加到当前正文末尾
                  </button>
                )}
                <button
                  type="button"
                  disabled={resolving}
                  onClick={() => onResolveRecoveryConflict('overwrite_server')}
                  className="text-xs px-3.5 py-2 rounded bg-[#826130] text-[#FAF8F3] hover:bg-[#6E5126] cursor-pointer disabled:opacity-50"
                >
                  {recoveryConflict.serverState === 'deleted'
                    ? '确认重新创建此日日记（写入恢复草稿）'
                    : '以恢复草稿覆盖当前数据库正文'}
                </button>
              </div>
            </section>
          )}

          {/* Section 1: OCC / Mirror Divergence on Unsaved Local Draft */}
          {(occConflict || divergedEntry) && (
            <section className="space-y-3 pb-5 border-b border-[#E4DCCB]">
              <div>
                <h3 className="text-sm font-semibold text-[#9E4732]">
                  {occConflict
                    ? '本地草稿基线已过期（其他窗口、手机同步或外部文件更新了此日日记）'
                    : '保存或删除期间外部 Markdown 文件产生了不同正文'}
                </h3>
                <p className="text-xs text-[#665D53] mt-1">
                  自动保存已暂停以保护你的文字。请对照两边全文，确认合并策略后再绑定新版本基线。
                </p>
              </div>

              <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                  <div className="text-xs font-medium text-[#7A6B56]">你的当前编辑草稿</div>
                  <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-60 overflow-y-auto text-[#2E2923]">
                    {normalizeLf(currentContentMd) || '（空正文）'}
                  </pre>
                </div>
                <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                  <div className="text-xs font-medium text-[#7A6B56]">
                    数据库最新正文
                    {occConflict ? `（sync_seq=${occConflict.current_sync_seq}）` : ''}
                  </div>
                  <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-60 overflow-y-auto text-[#2E2923]">
                    {normalizeLf(remoteText) ||
                      (occConflict?.current_state === 'deleted' ? '（已被删除）' : '（空正文）')}
                  </pre>
                </div>
              </div>

              <div className="flex flex-wrap items-center gap-2 pt-1">
                <button
                  type="button"
                  disabled={resolving}
                  onClick={() => onResolveOcc('use_latest')}
                  className="text-xs px-3.5 py-2 rounded border border-[#D4C7AF] bg-[#FAF8F3] text-[#2E2923] hover:bg-[#EFE9DC] cursor-pointer"
                >
                  采用数据库最新正文（放弃本地草稿）
                </button>
                <button
                  type="button"
                  disabled={resolving}
                  onClick={() => onResolveOcc('append_latest')}
                  className="text-xs px-3.5 py-2 rounded border border-[#C6B18D] bg-[#F3EAD9] text-[#5F4520] hover:bg-[#EAE0CB] cursor-pointer"
                >
                  合并两版（保留本地草稿并追加新版到末尾）
                </button>
                <button
                  type="button"
                  disabled={resolving}
                  onClick={() => onResolveOcc('use_mine')}
                  className="text-xs px-3.5 py-2 rounded bg-[#826130] text-[#FAF8F3] hover:bg-[#6E5126] cursor-pointer"
                >
                  以我的草稿覆盖最新版本
                </button>
              </div>
            </section>
          )}

          {/* Section 2: Sync / External .md DiaryConflictCopy List */}
          {conflictCopies.length > 0 && (
            <section className="space-y-3">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <h3 className="text-sm font-semibold text-[#2E2923]">
                    未解决的并发冲突副本（{conflictCopies.length} 份）
                  </h3>
                  <p className="text-xs text-[#665D53] mt-0.5">
                    来自双端离线并发编辑或外部 Markdown 冲突留存的完整原文。处理前会先加密持久化解决意图，防止中断重复追加。
                  </p>
                </div>
                {conflictCopies.length > 1 && (
                  <div className="flex items-center gap-1.5 flex-wrap">
                    {conflictCopies.map((copy, idx) => (
                      <button
                        key={copy.id}
                        type="button"
                        onClick={() => setSelectedCopyId(copy.id)}
                        className={`text-xs px-2.5 py-1 rounded border cursor-pointer ${
                          activeCopy?.id === copy.id
                            ? 'bg-[#826130] text-[#FAF8F3] border-[#826130]'
                            : 'bg-[#F5F2EA] text-[#665D53] border-[#DDD3BF]'
                        }`}
                      >
                        副本 #{idx + 1} · {copy.source_device_label || copy.source_device}
                      </button>
                    ))}
                  </div>
                )}
              </div>

              {activeCopy && (
                <div className="space-y-3">
                  <div className="grid grid-cols-1 md:grid-cols-2 gap-3">
                    <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                      <div className="text-xs font-medium text-[#7A6B56]">当前主正文</div>
                      <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-64 overflow-y-auto text-[#2E2923]">
                        {normalizeLf(currentContentMd) || '（空正文）'}
                      </pre>
                    </div>
                    <div className="rounded-lg border border-[#DDD3BF] bg-[#F5F2EA] p-3.5 space-y-2">
                      <div className="flex items-center justify-between text-xs text-[#7A6B56]">
                        <span className="font-medium">冲突副本全文</span>
                        <span className="font-mono text-[11px]">
                          {activeCopy.source_device_label || activeCopy.source_device} ·{' '}
                          {formatLocalDateTime(activeCopy.source_updated_at, { seconds: true }) ||
                            activeCopy.source_updated_at}
                        </span>
                      </div>
                      <pre className="text-xs font-editorial whitespace-pre-wrap leading-relaxed max-h-64 overflow-y-auto text-[#2E2923]">
                        {normalizeLf(activeCopy.content_md) || '（空正文）'}
                      </pre>
                    </div>
                  </div>

                  <div className="flex flex-wrap items-center gap-2 pt-1">
                    <button
                      type="button"
                      disabled={resolving}
                      onClick={() => onResolveCopy(activeCopy, 'keep_current')}
                      className="inline-flex items-center gap-1.5 text-xs px-3.5 py-2 rounded border border-[#D4C7AF] bg-[#FAF8F3] text-[#2E2923] hover:bg-[#EFE9DC] cursor-pointer disabled:opacity-50"
                    >
                      <Check className="w-3.5 h-3.5" />
                      <span>保留当前正文并标记解决</span>
                    </button>
                    <button
                      type="button"
                      disabled={resolving}
                      onClick={() => onResolveCopy(activeCopy, 'append')}
                      className="text-xs px-3.5 py-2 rounded border border-[#C6B18D] bg-[#F3EAD9] text-[#5F4520] hover:bg-[#EAE0CB] cursor-pointer disabled:opacity-50"
                    >
                      将副本追加到正文末尾并标记解决
                    </button>
                    <button
                      type="button"
                      disabled={resolving}
                      onClick={() => onResolveCopy(activeCopy, 'overwrite')}
                      className="text-xs px-3.5 py-2 rounded bg-[#826130] text-[#FAF8F3] hover:bg-[#6E5126] cursor-pointer disabled:opacity-50"
                    >
                      用冲突副本覆盖主正文并标记解决
                    </button>
                  </div>
                </div>
              )}
            </section>
          )}
        </div>
      </div>
    </div>
  );
};
