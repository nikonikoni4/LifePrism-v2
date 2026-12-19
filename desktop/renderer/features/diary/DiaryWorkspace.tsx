import React, { useEffect, useRef, useState } from 'react';
import {
  AlertTriangle,
  Bold,
  Calendar,
  Code,
  Heading2,
  Italic,
  List,
  Minus,
  PenLine,
  Quote,
  RefreshCw,
  Trash2,
  X,
} from 'lucide-react';
import { DIARY_MAX_CONTENT_CHARS } from '@bridge/schemas';
import { MediaDropOverlay, MediaStrip } from '@renderer/features/media';
import { DiaryMoodBar } from '@renderer/features/mood';
import { SafeMarkdown } from '@renderer/shared/markdown/SafeMarkdown';
import { countDiaryWords, formatChineseDate } from './diaryStats';
import type { DiarySessionState } from './editorSession';

export type DiaryViewMode = 'read' | 'edit' | 'split';

interface DiaryWorkspaceProps {
  dateKey: string;
  sessionState: DiarySessionState | null;
  loadingSnapshot: boolean;
  snapshotError: string | null;
  mirrorWarning: string | null;
  unresolvedConflictCount: number;
  mode: DiaryViewMode;
  streakDays: number;
  deleting: boolean;
  onModeChange: (mode: DiaryViewMode) => void;
  backLabel?: string | null;
  onExit?: () => void;
  onContentChange: (nextContent: string) => void;
  onComposingChange: (composing: boolean) => void;
  onSaveNow: () => void;
  onVerifyUnknownCommit: () => void;
  onDeleteEntry: () => void;
  onOpenConflictDrawer: () => void;
  onApplyRecoveredDraft: () => void;
  onDiscardRecoveredDraft: () => void;
  onRetrySnapshot: () => void;
  onOpenExternalLink: (url: string) => void;
  onOpenMobileSidebar: () => void;
  onOpenMood: () => void;
}

export const DiaryWorkspace: React.FC<DiaryWorkspaceProps> = ({
  dateKey,
  sessionState,
  loadingSnapshot,
  snapshotError,
  mirrorWarning,
  unresolvedConflictCount,
  mode,
  streakDays,
  deleting,
  onModeChange,
  onExit,
  backLabel,
  onContentChange,
  onComposingChange,
  onSaveNow,
  onVerifyUnknownCommit,
  onDeleteEntry,
  onOpenConflictDrawer,
  onApplyRecoveredDraft,
  onDiscardRecoveredDraft,
  onRetrySnapshot,
  onOpenExternalLink,
  onOpenMobileSidebar,
  onOpenMood,
}) => {
  const [confirmDelete, setConfirmDelete] = useState(false);
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const editorScopeRef = useRef<HTMLDivElement | null>(null);
  const [isDraggingMedia, setIsDraggingMedia] = useState(false);

  const dateInfo = formatChineseDate(dateKey);
  const content = sessionState?.contentMd ?? '';
  const wordCount = countDiaryWords(content);
  const hasContent = content.trim().length > 0;
  const overLengthLimit = content.length > DIARY_MAX_CONTENT_CHARS;
  const editorDisabled = !sessionState || sessionState.frozenForQuit;

  useEffect(() => {
    setConfirmDelete(false);
  }, [dateKey]);

  const insertMarkdown = (before: string, after = '', placeholder = '') => {
    if (editorDisabled) return;
    const el = textareaRef.current;
    if (!el) {
      onContentChange(`${content}${before}${placeholder}${after}`);
      return;
    }
    const start = el.selectionStart;
    const end = el.selectionEnd;
    const selected = content.slice(start, end) || placeholder;
    const next = content.slice(0, start) + before + selected + after + content.slice(end);
    onContentChange(next);

    requestAnimationFrame(() => {
      el.focus();
      const cursorStart = start + before.length;
      const cursorEnd = cursorStart + selected.length;
      el.setSelectionRange(cursorStart, cursorEnd);
    });
  };

  const handleStartWriting = () => {
    onModeChange('edit');
    requestAnimationFrame(() => {
      textareaRef.current?.focus();
    });
  };

  const renderStatusText = (): { text: string; tone: 'muted' | 'warn' | 'error' } | null => {
    if (!sessionState) return null;
    if (sessionState.phase === 'conflict') {
      return { text: '发现版本冲突 · 已暂停自动保存', tone: 'error' };
    }
    if (sessionState.phase === 'recovery_conflict') {
      return { text: '恢复草稿基线已过期 · 请对照合并', tone: 'error' };
    }
    if (sessionState.phase === 'mirror_diverged') {
      return { text: '外部 .md 文件已变更 · 请对照', tone: 'error' };
    }
    if (sessionState.phase === 'unknown_commit') {
      return { text: '上次保存结果待核实 · 已暂停自动重试', tone: 'error' };
    }
    if (sessionState.phase === 'instance_mismatch') {
      return { text: '数据库实例已切换 · 草稿已隔离', tone: 'error' };
    }
    if (sessionState.phase === 'error') {
      return { text: sessionState.errorMessage || '保存失败 · 草稿保留', tone: 'error' };
    }
    if (sessionState.phase === 'saving') {
      return { text: '保存中…', tone: 'muted' };
    }
    if (sessionState.phase === 'dirty') {
      if (sessionState.draftError) {
        return { text: sessionState.draftError, tone: 'error' };
      }
      if (
        sessionState.protectedByOs &&
        sessionState.protectedRevision >= sessionState.revision &&
        sessionState.revision > 0
      ) {
        return { text: '草稿已加密保护', tone: 'muted' };
      }
      return { text: '编辑中…', tone: 'muted' };
    }
    if (sessionState.mirrorStatus === 'pending_retry') {
      return { text: '本地已保存 · .md 镜像待自动重试', tone: 'warn' };
    }
    if (sessionState.mirrorStatus === 'needs_review') {
      return { text: '本地已保存 · .md 镜像需人工核对', tone: 'warn' };
    }
    if (sessionState.phase === 'saved' && hasContent) {
      return { text: '本地已保存', tone: 'muted' };
    }
    return null;
  };

  const statusBadge = renderStatusText();
  const hasBlockingConflict =
    sessionState?.phase === 'conflict' ||
    sessionState?.phase === 'recovery_conflict' ||
    sessionState?.phase === 'mirror_diverged' ||
    sessionState?.phase === 'instance_mismatch';

  return (
    <main className="paper-canvas relative flex-1 min-w-0 h-full flex flex-col overflow-hidden">
      {/* Top Utility Header */}
      <header className="relative z-10 flex items-center justify-between gap-3 px-4 sm:px-8 lg:px-10 py-3.5 border-b border-[#E4DCCB] bg-[#F5F2EA]/85 backdrop-blur-xs">
        <div className="flex items-center gap-2.5 min-w-0">
          <button
            type="button"
            onClick={onOpenMobileSidebar}
            aria-label="打开日期热力图侧边栏"
            className="@5xl/diary:hidden inline-flex items-center gap-1 text-xs text-[#6B6358] hover:text-[#2E2923] border border-[#DDD4C2] px-2 py-1.5 rounded cursor-pointer shrink-0 whitespace-nowrap"
          >
            <Calendar className="w-3.5 h-3.5 text-[#9A7742]" />
            <span>日历</span>
          </button>

          <div className="flex items-baseline gap-2.5 min-w-0 truncate">
            <h1 className="font-editorial text-sm sm:text-lg font-medium text-[#2E2923] whitespace-nowrap shrink-0 tabular-nums">
              <span className="hidden sm:inline">{dateInfo.fullLabel}</span>
              <span className="sm:hidden">{dateInfo.shortLabel}</span>
            </h1>
            <span className="hidden sm:inline text-xs text-[#6D6458] whitespace-nowrap shrink-0">
              {dateInfo.weekday}
            </span>
            <span aria-hidden="true" className="hidden sm:inline text-[#CFC4B1]">·</span>
            <span
              data-testid="active-word-count"
              className="hidden sm:inline text-xs text-[#6D6458] tabular-nums whitespace-nowrap shrink-0"
            >
              {wordCount} 字
            </span>
            {statusBadge && (
              <>
                <span
                  aria-hidden="true"
                  className={
                    statusBadge.tone === 'muted'
                      ? 'hidden md:inline text-[#CFC4B1]'
                      : 'inline text-[#CFC4B1]'
                  }
                >
                  ·
                </span>
                <span
                  data-testid="diary-save-status"
                  className={`${
                    statusBadge.tone === 'muted' ? 'hidden md:inline' : 'inline'
                  } text-xs whitespace-nowrap shrink-0 ${
                    statusBadge.tone === 'error'
                      ? 'text-[#9E4732] font-medium'
                      : statusBadge.tone === 'warn'
                        ? 'text-[#8A5A00] font-medium'
                        : 'text-[#6D6458]'
                  }`}
                >
                  {statusBadge.text}
                </span>
              </>
            )}
          </div>
        </div>

        <div className="flex items-center gap-2 sm:gap-3 shrink-0">
          {(hasBlockingConflict || unresolvedConflictCount > 0) && (
            <button
              type="button"
              onClick={onOpenConflictDrawer}
              className="inline-flex items-center gap-1.5 px-2.5 py-1.5 text-xs font-medium rounded border border-[#D8A497] bg-[#F8ECE8] text-[#9E4732] hover:bg-[#F3DFD9] transition-colors cursor-pointer"
            >
              <AlertTriangle className="w-3.5 h-3.5" />
              <span>
                {hasBlockingConflict
                  ? '处理版本冲突'
                  : `冲突副本 (${unresolvedConflictCount})`}
              </span>
            </button>
          )}

          {sessionState?.phase === 'unknown_commit' && (
            <button
              type="button"
              onClick={onVerifyUnknownCommit}
              className="inline-flex items-center gap-1 px-2.5 py-1.5 text-xs font-medium rounded border border-[#D8A497] bg-[#F8ECE8] text-[#9E4732] hover:bg-[#F3DFD9] cursor-pointer"
            >
              <RefreshCw className="w-3 h-3" />
              <span>核实写入状态</span>
            </button>
          )}

          {sessionState?.phase === 'error' && (
            <button
              type="button"
              onClick={onSaveNow}
              className="inline-flex items-center gap-1 px-2.5 py-1.5 text-xs rounded border border-[#D4C7AF] bg-[#FAF8F3] text-[#7E6134] hover:bg-[#EFE9DC] cursor-pointer"
            >
              <RefreshCw className="w-3 h-3" />
              <span>重试保存</span>
            </button>
          )}

          {/* Read / Edit / Split Segmented Mode Control */}
          <div
            role="tablist"
            aria-label="日记视图模式"
            className="flex items-center bg-[#EBE5D8] p-0.5 rounded"
          >
            {(
              [
                { id: 'read', label: '阅读' },
                { id: 'edit', label: '编辑' },
                { id: 'split', label: '分栏' },
              ] as const
            ).map((tab) => (
              <button
                key={tab.id}
                type="button"
                role="tab"
                aria-selected={mode === tab.id}
                onClick={() => onModeChange(tab.id)}
                className={[
                  'px-2.5 sm:px-3 py-1 text-xs rounded-sm transition-colors whitespace-nowrap shrink-0 cursor-pointer',
                  tab.id === 'split' ? 'hidden md:inline-flex' : '',
                  mode === tab.id
                    ? 'bg-[#FAF8F3] text-[#2E2923] font-medium'
                    : 'text-[#665D53] hover:text-[#2E2923]',
                ].join(' ')}
              >
                {tab.label}
              </button>
            ))}
          </div>

          {onExit && (
            <button
              type="button"
              onClick={onExit}
              aria-label={'返回' + (backLabel ?? '心灵空间')}
              title={'返回' + (backLabel ?? '心灵空间')}
              className="p-1.5 rounded-full text-[#6D6458] hover:text-[#2E2923] hover:bg-[#EBE5D8] transition-colors cursor-pointer shrink-0"
            >
              <X className="w-4 h-4" />
            </button>
          )}
        </div>
      </header>

      {/* Emergency Draft Load / Decryption Failure Notice (raw file preserved on disk) */}
      {sessionState?.draftLoadError && (
        <div className="px-6 py-2.5 bg-[#F8ECE8] border-b border-[#E2C2B9] text-xs text-[#9E4732]">
          无法读取此日的本地加密应急草稿（{sessionState.draftLoadError}），原始文件已原样保留，未被删除或覆盖。
        </div>
      )}

      {/* Mirror Reconcile Warning */}
      {mirrorWarning && (
        <div className="px-6 py-2 bg-[#F6EFE0] border-b border-[#E3D3B3] text-xs text-[#7A5416]">
          {mirrorWarning}
        </div>
      )}

      {/* Length Limit Guardrail Notice */}
      {overLengthLimit && (
        <div className="px-6 py-2 bg-[#F8ECE8] border-b border-[#E2C2B9] text-xs text-[#9E4732]">
          当前正文长度（{content.length.toLocaleString()} 字）已超出单篇日记上限（
          {DIARY_MAX_CONTENT_CHARS.toLocaleString()} 字），请精简后再保存。
        </div>
      )}

      {/* Emergency Draft Recovery Banner */}
      {sessionState?.pendingRecoveryDraft && (
        <div className="px-6 py-2.5 bg-[#EAE3D3] border-b border-[#DCD1BC] flex items-center justify-between gap-4 text-xs text-[#4F463B]">
          <span>
            发现 {dateKey} 有一份上次未提交的本地加密草稿（修订 #{sessionState.pendingRecoveryDraft.revision}，原基线 sync_seq={sessionState.pendingRecoveryDraft.baseSyncSeq}），是否恢复？
          </span>
          <div className="flex items-center gap-3 shrink-0">
            <button
              type="button"
              onClick={onApplyRecoveredDraft}
              className="text-[#82602D] font-medium underline underline-offset-2 cursor-pointer"
            >
              恢复草稿
            </button>
            <button
              type="button"
              onClick={onDiscardRecoveredDraft}
              className="text-[#665D53] hover:text-[#2E2923] cursor-pointer"
            >
              忽略并清除
            </button>
          </div>
        </div>
      )}

      {/* Snapshot Load Error (never masquerade load failure as empty diary!) */}
      {snapshotError ? (
        <div className="flex-1 flex items-center justify-center p-8">
          <div className="max-w-md w-full rounded-xl border border-[#DFC7BE] bg-[#FAF6F4] p-6 text-center space-y-3">
            <h2 className="font-editorial text-lg text-[#9E4732] font-medium">无法读取当日日记</h2>
            <p className="text-xs text-[#6B5D56] leading-relaxed">{snapshotError}</p>
            <button
              type="button"
              onClick={onRetrySnapshot}
              className="text-xs px-4 py-2 rounded bg-[#826130] text-[#FAF8F3] hover:bg-[#6E5126] cursor-pointer"
            >
              重新读取
            </button>
          </div>
        </div>
      ) : loadingSnapshot && !sessionState ? (
        <div className="flex-1 flex items-center justify-center text-xs text-[#6D6458]">
          正在载入 {dateInfo.fullLabel} 的日记…
        </div>
      ) : mode === 'read' && !hasContent ? (
        /* Serene Empty Date State */
        <div className="flex-1 overflow-y-auto flex items-center justify-center p-8">
          <div className="relative max-w-lg w-full">
            <MediaStrip ownerType="diary" ownerId={dateKey} editable={false} />
            <div className="text-center py-8">
              <svg
                aria-hidden="true"
                viewBox="0 0 260 260"
                className="w-48 h-48 mx-auto mb-3 pointer-events-none"
              >
                <circle
                  cx="130"
                  cy="130"
                  r="52"
                  fill="rgba(232, 224, 208, 0.32)"
                  stroke="#D9CBB2"
                  strokeWidth="0.8"
                />
                <circle cx="130" cy="130" r="82" fill="none" stroke="#E4DAC7" strokeWidth="0.7" />
                <circle cx="130" cy="130" r="112" fill="none" stroke="#ECE4D4" strokeWidth="0.6" />
                <text
                  x="130"
                  y="124"
                  textAnchor="middle"
                  fill="#826130"
                  fontSize="11"
                  letterSpacing="3"
                >
                  · {dateInfo.romanMonth} ·
                </text>
                <text
                  x="130"
                  y="148"
                  textAnchor="middle"
                  fill="#6E5838"
                  fontSize="16"
                  letterSpacing="3"
                >
                  未记录
                </text>
              </svg>

              <h2 className="font-editorial text-2xl text-[#2E2923] font-medium">
                {dateInfo.fullLabel}
              </h2>
              <p className="font-editorial text-sm text-[#665D53] mt-3 leading-relaxed">
                {sessionState?.baseState === 'deleted'
                  ? '该日日记此前已删除。若重新编写，将以明确确认后的新版本记录这一天。'
                  : '这一天还没有写日记。写下今天的见闻或想法，点亮你的热力图与连续记录。'}
              </p>
              <button
                type="button"
                onClick={handleStartWriting}
                className="mt-7 inline-flex items-center gap-2 px-5 py-2.5 text-sm font-medium bg-[#826130] text-[#FAF8F3] rounded hover:bg-[#6E5126] transition-colors cursor-pointer"
              >
                <PenLine className="w-4 h-4" />
                <span>写这一天的日记</span>
              </button>
            </div>
          </div>
        </div>
      ) : mode === 'read' ? (
        /* Editorial Reading Sheet — Apple Journal natural media-into-prose flow */
        <div className="flex-1 overflow-y-auto px-6 sm:px-10 lg:px-16 py-8 lg:py-10">
          <article className="relative max-w-2xl mx-auto">
            {/* Daily Mood Summary & Quick-Entry Link (心情.md §3.4) */}
            <DiaryMoodBar dateKey={dateKey} onOpenMood={onOpenMood} />

            {/* Borderless Top Media Collage (hidden cleanly when empty) */}
            <MediaStrip ownerType="diary" ownerId={dateKey} editable={false} />

            {/* Safe Rendered Markdown Body flowing directly beneath media */}
            <div className="mt-1">
              <SafeMarkdown content={content} onOpenLink={onOpenExternalLink} />
            </div>

            {/* Quiet Editorial Footer Actions */}
            <footer className="mt-14 pt-6 border-t border-[#E4DCCB] flex items-center justify-between flex-wrap gap-4 text-xs text-[#6D6458]">
              <div className="flex items-center gap-2 tabular-nums">
                <span>{wordCount} 字</span>
                {streakDays > 0 && (
                  <>
                    <span aria-hidden="true">·</span>
                    <span>当前连续记录 {streakDays} 天</span>
                  </>
                )}
              </div>

              <div className="flex items-center gap-4">
                <button
                  type="button"
                  onClick={() => onModeChange('edit')}
                  className="inline-flex items-center gap-1.5 text-[#7E6134] hover:text-[#5B431D] transition-colors cursor-pointer"
                >
                  <PenLine className="w-3.5 h-3.5" />
                  <span>继续编辑</span>
                </button>

                {confirmDelete ? (
                  <div className="inline-flex items-center gap-2">
                    <span className="text-[#9E4732]">确认删除此篇？</span>
                    <button
                      type="button"
                      disabled={deleting}
                      onClick={() => {
                        onDeleteEntry();
                        setConfirmDelete(false);
                      }}
                      className="text-[#9E4732] font-medium underline underline-offset-2 cursor-pointer disabled:opacity-40"
                    >
                      {deleting ? '删除中…' : '删除'}
                    </button>
                    <button
                      type="button"
                      onClick={() => setConfirmDelete(false)}
                      className="text-[#665D53] hover:text-[#2E2923] cursor-pointer"
                    >
                      取消
                    </button>
                  </div>
                ) : (
                  <button
                    type="button"
                    onClick={() => setConfirmDelete(true)}
                    className="inline-flex items-center gap-1 text-[#6D6458] hover:text-[#9E4732] transition-colors cursor-pointer"
                  >
                    <Trash2 className="w-3.5 h-3.5" />
                    <span>删除</span>
                  </button>
                )}
              </div>
            </footer>
          </article>
        </div>
      ) : (
        /* Edit or Split View */
        <div ref={editorScopeRef} className="relative flex-1 min-h-0 flex flex-col">
          <MediaDropOverlay visible={isDraggingMedia} variant="editorial" />
          {/* Lightweight Markdown Formatting Ribbon */}
          <div className="px-5 sm:px-8 lg:px-10 py-2 border-b border-[#E6DFCF] bg-[#F3EFE6]/80 flex items-center justify-between flex-wrap gap-3">
            <div className="flex items-center gap-1" role="toolbar" aria-label="Markdown 格式工具栏">
              {[
                { label: '一级标题', icon: Heading2, action: () => insertMarkdown('# ', '', '今日标题') },
                { label: '加粗', icon: Bold, action: () => insertMarkdown('**', '**', '重点文字') },
                { label: '斜体', icon: Italic, action: () => insertMarkdown('*', '*', '斜体文字') },
                { label: '引用', icon: Quote, action: () => insertMarkdown('\n> ', '', '摘录或感悟') },
                { label: '无序列表', icon: List, action: () => insertMarkdown('\n- ', '', '列表项') },
                { label: '分割线', icon: Minus, action: () => insertMarkdown('\n\n---\n\n', '', '') },
                { label: '行内代码', icon: Code, action: () => insertMarkdown('`', '`', 'code') },
              ].map((tool) => {
                const Icon = tool.icon;
                return (
                  <button
                    key={tool.label}
                    type="button"
                    disabled={editorDisabled}
                    onClick={tool.action}
                    aria-label={tool.label}
                    title={tool.label}
                    className="p-1.5 text-[#6D6458] hover:text-[#2E2923] hover:bg-[#E7E0D1] rounded transition-colors cursor-pointer disabled:opacity-40"
                  >
                    <Icon className="w-4 h-4" />
                  </button>
                );
              })}
            </div>

            <div className="flex items-center gap-3 text-xs text-[#6D6458]">
              <span>纯 Markdown · 同步镜像至本地 .md</span>
              <button
                type="button"
                disabled={editorDisabled}
                onClick={onSaveNow}
                className="px-2.5 py-1 rounded border border-[#D8CCB7] bg-[#FAF8F3] text-[#6B4E22] hover:bg-[#EFE9DC] cursor-pointer disabled:opacity-40"
              >
                立即保存
              </button>
            </div>
          </div>

          <div className={`flex-1 min-h-0 grid ${mode === 'split' ? 'md:grid-cols-2' : 'grid-cols-1'}`}>
            {/* Markdown Input Pane (with Top Media Strip) */}
            <div
              className={`flex flex-col min-h-0 overflow-y-auto px-6 sm:px-10 py-6 ${
                mode === 'split' ? 'md:border-r border-[#E4DCCB]' : ''
              }`}
            >
              <div className={mode === 'split' ? 'w-full flex-1 flex flex-col' : 'max-w-2xl w-full mx-auto flex-1 flex flex-col'}>
                <MediaStrip
                  ownerType="diary"
                  ownerId={dateKey}
                  editable={true}
                  intakeScopeRef={editorScopeRef}
                  intakeDisabled={editorDisabled}
                  onDraggingFilesChange={setIsDraggingMedia}
                />

                <label htmlFor="diary-content-input" className="sr-only">
                  日记正文（纯 Markdown）
                </label>
                <textarea
                  ref={textareaRef}
                  id="diary-content-input"
                  value={content}
                  disabled={editorDisabled}
                  onChange={(e) => onContentChange(e.target.value)}
                  onCompositionStart={() => onComposingChange(true)}
                  onCompositionEnd={(e) => {
                    onComposingChange(false);
                    onContentChange(e.currentTarget.value);
                  }}
                  placeholder={
                    editorDisabled
                      ? '正在连接并绑定当日编辑会话…'
                      : `写下 ${dateInfo.shortLabel} 的日记…\n\n支持轻量 Markdown（# 标题、> 引用、**加粗**、- 列表）。\n顶部可直接添加图片、视频与音频附件。`
                  }
                  className="w-full flex-1 min-h-[400px] bg-transparent font-editorial text-[16.5px] leading-[1.95] text-[#332E28] placeholder:text-[#8A8072] resize-none focus:outline-none disabled:opacity-60"
                />
              </div>
            </div>

            {/* Live Markdown Preview Pane (Split Mode) */}
            {mode === 'split' && (
              <div className="hidden md:block overflow-y-auto px-8 lg:px-12 py-6 bg-[#F8F6F0]/65">
                <div className="max-w-xl mx-auto">
                  <div className="text-xs text-[#6D6458] mb-4">实时预览</div>
                  <SafeMarkdown
                    content={content || '*在左侧输入 Markdown 内容，此处实时呈现排版效果…*'}
                    onOpenLink={onOpenExternalLink}
                  />
                </div>
              </div>
            )}
          </div>
        </div>
      )}
    </main>
  );
};
