import { handleHomeLayout } from './homeLayout';
import { lstat, mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { BrowserWindow, clipboard, ClipboardItem, dialog, ipcMain, shell, type IpcMainInvokeEvent } from 'electron';
import { z } from 'zod';
import { activityCommand } from '@bridge/activity';
import { habitsCommand } from '@bridge/habits';
import { timeBlocksCommand } from '@bridge/timeBlocks';
import { chatCommand } from '@bridge/chat';
import { settingsCommand, type Results } from '@bridge/settings';
import type { ShellPreferences } from './shellPreferences';
import { probeLanSyncHost } from './syncProbe';
import { sessionTrace, revealClassificationTrace } from './sessionTrace';
import { IPC_CHANNELS, IPC_EVENTS, type WindowPurpose } from '@bridge/channels';
import {
  recordChangeSchema,
  recordLoadSchema,
  diaryConflictIntentListSchema,
  diaryConflictIntentLookupSchema,
  diaryConflictIntentSchema,
  diaryDeleteRequestSchema,
  diaryDraftClearSchema,
  diaryDraftLookupSchema,
  diaryDraftSaveSchema,
  diaryListConflictsSchema,
  diaryListParamsSchema,
  diarySaveRequestSchema,
  instanceIdSchema,
  localDateSchema,
  mediaDeleteSchema,
  mediaOwnerSchema,
  mediaPickUploadSchema,
  mediaSortOrderSchema,
  mediaTranscriptSchema,
  mediaUploadBytesSchema,
  mediaUploadFromClipboardSchema,
  moodCreateEntrySchema,
  moodCreateFactorSchema,
  moodCreateWordSchema,
  moodDeleteEntrySchema,
  moodDeleteFactorSchema,
  moodDeleteWordSchema,
  moodListEntriesSchema,
  moodReorderSchema,
  moodUpdateEntrySchema,
  moodUpdateFactorSchema,
  moodUpdateWordSchema,
  openExternalSafeSchema,
  quitConfirmSchema,
  reconcileMirrorSchema,
  resolveConflictSchema,
} from '@bridge/schemas';
import type {
  DataChangeEventDto,
  MediaBatchUploadOutcomeDto,
  MediaPickUploadOutcomeDto,
} from '@bridge/types';
import type { BackendProcessManager } from './backendProcess';
import type { EmergencyDraftStore } from './draftStore';
import { type LocalApiClient } from './localApiClient';
import {
  extractClipboardMediaEntries,
  SUPPORTED_MEDIA_EXTS,
  uploadMediaByteItems,
  uploadMediaFilePaths,
} from './mediaUpload';

export interface RegisteredWindowMeta {
  window: BrowserWindow;
  purpose: WindowPurpose;
}

export function registerIpcHandlers(deps: {
  userDataDir: string;
  preferences: ShellPreferences;
  backend: BackendProcessManager;
  apiClient: LocalApiClient;
  draftStore: EmergencyDraftStore;
  getWindowMeta: (webContentsId: number) => RegisteredWindowMeta | null;
  isTrustedFrameUrl: (url: string) => boolean;
  broadcastDataChange: (event: DataChangeEventDto) => void;
  onQuitConfirmed: (requestId: string, ok: boolean, reason?: string) => void;
}): void {
  const {
    backend,
    apiClient,
    draftStore,
    getWindowMeta,
    isTrustedFrameUrl,
    broadcastDataChange,
    onQuitConfirmed,
  } = deps;

  function authorizeSender(
    event: IpcMainInvokeEvent,
    allowedPurposes: readonly WindowPurpose[],
  ): RegisteredWindowMeta {
    const meta = getWindowMeta(event.sender.id);
    if (!meta || meta.window.isDestroyed()) {
      throw new Error('UNAUTHORIZED_WINDOW');
    }
    if (!allowedPurposes.includes(meta.purpose)) {
      throw new Error('FORBIDDEN_WINDOW_PURPOSE');
    }
    if (event.senderFrame !== event.sender.mainFrame) {
      throw new Error('FORBIDDEN_SUBFRAME_CALL');
    }
    const frameUrl = event.senderFrame?.url ?? '';
    if (!isTrustedFrameUrl(frameUrl)) {
      throw new Error('UNTRUSTED_FRAME_ORIGIN');
    }
    return meta;
  }

  function emitScopedChange(
    connectionGen: number,
    instanceId: string,
    scope: DataChangeEventDto['scope'],
    extra?: Omit<Partial<DataChangeEventDto>, 'connectionGen' | 'instanceId' | 'scope'>,
  ): void {
    broadcastDataChange({
      connectionGen,
      instanceId,
      scope,
      ...extra,
    });
  }

  ipcMain.handle(IPC_CHANNELS.HOME, (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    return handleHomeLayout(deps.userDataDir, backend.getStatus().instanceId, raw);
  });

  ipcMain.handle(IPC_CHANNELS.ACTIVITY, (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = activityCommand.safeParse(raw);
    if (!parsed.success) throw new Error('请检查活动筛选条件或分类信息');
    return apiClient.activity(parsed.data);
  });

  ipcMain.handle(IPC_CHANNELS.HABITS, async (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = habitsCommand.safeParse(raw);
    if (!parsed.success) throw new Error('请检查习惯内容和日期');
    const res = await apiClient.habits(parsed.data);
    if (parsed.data.kind === 'write') emitScopedChange(res.connectionGen, res.instanceId, 'habits');
    return res.data;
  });

  ipcMain.handle(IPC_CHANNELS.TIME_BLOCKS, async (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = timeBlocksCommand.safeParse(raw);
    if (!parsed.success) throw new Error('请检查时段记录的内容、时间范围或颜色');
    const res = await apiClient.timeBlocks(parsed.data);
    if (parsed.data.kind !== 'list') {
      emitScopedChange(res.connectionGen, res.instanceId, 'time_blocks');
    }
    return res.data;
  });

  ipcMain.handle(IPC_CHANNELS.CHAT, async (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = chatCommand.safeParse(raw);
    if (!parsed.success) throw new Error('请检查输入内容与长度限制');
    const cmd = parsed.data;
    if (cmd.kind === 'openAgentDir') {
      const conn = backend.getActiveConnection();
      if (!conn || conn.connectionGen !== cmd.generation || conn.instanceId !== cmd.instance_id) {
        return { opened: false, reason: '本地服务连接已变化，请稍后重试' };
      }
      const agentDir = join(backend.getDataDir(), 'agent');
      try {
        await mkdir(agentDir, { recursive: true });
        const info = await lstat(agentDir);
        if (info.isSymbolicLink() || !info.isDirectory()) {
          return { opened: false, reason: 'agent 目录状态异常，已拒绝打开' };
        }
        const err = await shell.openPath(agentDir);
        return err ? { opened: false, reason: err } : { opened: true };
      } catch {
        return { opened: false, reason: '无法打开 agent 目录' };
      }
    }
    return apiClient.chat(cmd, (progress) => {
      if (cmd.kind !== 'send' || event.sender.isDestroyed()) return;
      authorizeSender(event, ['main']);
      event.senderFrame?.send(IPC_EVENTS.CHAT_PROGRESS, { runId: cmd.run_id, progress });
    });
  });

  ipcMain.handle(IPC_CHANNELS.SETTINGS, async (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = settingsCommand.safeParse(raw);
    if (!parsed.success) {
      if(raw && typeof raw==='object' && 'kind' in raw && raw.kind==='s3'){
        const field = parsed.error.issues[0]?.path.at(-1);
        const label = field==='peer_id'?'配对设备编号':field==='recovery_key'?'恢复密钥':field==='passphrase'?'附加口令':field==='write'||field==='action'?'授权操作（请重启更新后的桌面端）':'请求参数';
        throw new Error('对象存储未执行，'+label+'无效');
      }
      throw new Error('设置参数无效，请检查名称、地址和数值范围');
    }
    const cmd = parsed.data;
    if (cmd.kind === 'shell') return deps.preferences.read();
    if (
      ['classificationMonitor', 'classificationDetail', 'setClassificationTrace', 'revealClassificationTrace'].includes(cmd.kind)
      && !deps.preferences.read().developer
    ) {
      throw new Error('请先开启开发者模式');
    }
    if (cmd.kind === 'revealClassificationTrace') {
      return revealClassificationTrace(
        backend.getDataDir(), cmd.started.substring(0, 10), cmd.id, (file) => shell.showItemInFolder(file),
      );
    }
    if (cmd.kind === 'sessionTrace') {
      if (!deps.preferences.read().developer) throw new Error('请先开启开发者模式');
      return sessionTrace(backend.getDataDir(), cmd, (file) => shell.showItemInFolder(file));
    }
    if (cmd.kind === 'setShell') {
      return deps.preferences.update(cmd.key, cmd.enabled, backend, enabled =>
        apiClient.setTransferEnabled(enabled));
    }
    if (cmd.kind === 'personalTransfer' && !deps.preferences.flags.transfer) {
      throw new Error('请先启用文件传输。');
    }
    if (cmd.kind === 'personalTransfer' && cmd.data.op === 'copyImage') {
      // The renderer normalizes raster formats to PNG. Keep clipboard bytes local to Electron.
      const bytes = Buffer.from(cmd.data.png);
      if (bytes.toString('hex', 0, 16) !== '89504e470d0a1a0a0000000d49484452' ||
        bytes.readUInt32BE(16) * bytes.readUInt32BE(20) > 32_000_000) throw new Error('无法复制这张图片。');
      const blob = new Blob([bytes], { type: 'image/png' });
      await clipboard.write([new ClipboardItem({ 'image/png': blob })]);
      return { copied: true };
    }
    if (cmd.kind === 'probeSync') {
      const [host, peers] = await Promise.all([
        apiClient.settings({ kind: 'network' }) as Promise<Results['network']>,
        apiClient.settings({ kind: 'peers' }) as Promise<Results['peers']>,
      ]);
      return probeLanSyncHost(host, peers, cmd.address);
    }
    return apiClient.settings(cmd);
  });

  ipcMain.handle(IPC_CHANNELS.BACKEND_GET_STATUS, (event) => {
    authorizeSender(event, ['main']);
    return backend.getStatus();
  });

  ipcMain.handle(IPC_CHANNELS.BACKEND_GET_HEALTH, async (event) => {
    authorizeSender(event, ['main']);
    return apiClient.getHealth();
  });

  ipcMain.handle(IPC_CHANNELS.BACKEND_RESTART, async (event) => {
    authorizeSender(event, ['main']);
    return backend.restart();
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_LIST, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryListParamsSchema.parse(rawParams);
    return apiClient.listDiaries(params);
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_GET_SNAPSHOT, async (event, rawDate: unknown) => {
    authorizeSender(event, ['main']);
    const date = localDateSchema.parse(rawDate);
    return apiClient.getDiarySnapshot(date);
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_SAVE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = diarySaveRequestSchema.parse(rawInput);
    const outcome = await apiClient.saveDiary(input);
    if (outcome.ok) {
      emitScopedChange(input.connectionGen, outcome.entry.instance_id, 'diary', {
        dates: [input.date],
      });
    }
    return outcome;
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_DELETE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = diaryDeleteRequestSchema.parse(rawInput);
    const outcome = await apiClient.deleteDiary(input);
    if (outcome.ok) {
      emitScopedChange(input.connectionGen, outcome.result.instance_id, 'diary', {
        dates: [input.date],
      });
    }
    return outcome;
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_LIST_CONFLICTS, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryListConflictsSchema.parse(rawParams);
    return apiClient.listConflicts(params);
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_RESOLVE_CONFLICT, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = resolveConflictSchema.parse(rawInput);
    const resolved = await apiClient.resolveConflict(
      input.conflictId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(resolved.connectionGen, resolved.instanceId, 'conflicts', {
      dates: [resolved.copy.diary_date],
    });
    return resolved.copy;
  });

  ipcMain.handle(IPC_CHANNELS.DIARY_RECONCILE_MIRROR, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = reconcileMirrorSchema.parse(rawParams);
    const reconciled = await apiClient.reconcileMirror(params);
    const affectedDates = Object.keys(reconciled.result.actions);
    if (affectedDates.length > 0) {
      emitScopedChange(reconciled.connectionGen, reconciled.instanceId, 'mirror', {
        dates: affectedDates,
      });
    }
    return reconciled.result;
  });

  ipcMain.handle(IPC_CHANNELS.DRAFT_SAVE_DIARY, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = diaryDraftSaveSchema.parse(rawInput);
    return draftStore.saveDiaryDraft(input);
  });

  ipcMain.handle(IPC_CHANNELS.DRAFT_LOAD_DIARY, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryDraftLookupSchema.parse(rawParams);
    return draftStore.loadDiaryDraftResult(params.instanceId, params.date);
  });

  ipcMain.handle(IPC_CHANNELS.DRAFT_CLEAR_DIARY, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryDraftClearSchema.parse(rawParams);
    const cleared = await draftStore.clearDiaryDraft(params);
    return { cleared };
  });

  ipcMain.handle(IPC_CHANNELS.DRAFT_LIST_DIARIES, async (event, rawInstanceId: unknown) => {
    authorizeSender(event, ['main']);
    const instanceId = instanceIdSchema.parse(rawInstanceId);
    return draftStore.listDiaryDrafts(instanceId);
  });

  ipcMain.handle(IPC_CHANNELS.CONFLICT_INTENT_SAVE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const intent = diaryConflictIntentSchema.parse(rawInput);
    return draftStore.saveConflictIntent(intent);
  });

  ipcMain.handle(IPC_CHANNELS.CONFLICT_INTENT_LOAD, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryConflictIntentLookupSchema.parse(rawParams);
    return draftStore.loadConflictIntent(params.instanceId, params.date, params.conflictId);
  });

  ipcMain.handle(IPC_CHANNELS.CONFLICT_INTENT_LIST, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryConflictIntentListSchema.parse(rawParams);
    return draftStore.listConflictIntents(params.instanceId, params.date);
  });

  ipcMain.handle(IPC_CHANNELS.CONFLICT_INTENT_CLEAR, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = diaryConflictIntentLookupSchema.parse(rawParams);
    const cleared = await draftStore.clearConflictIntent(
      params.instanceId,
      params.date,
      params.conflictId,
    );
    return { cleared };
  });

  ipcMain.handle(IPC_CHANNELS.MEDIA_LIST, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = mediaOwnerSchema.parse(rawParams);
    return apiClient.listMedia(params);
  });

  ipcMain.handle(
    IPC_CHANNELS.MEDIA_PICK_AND_UPLOAD,
    async (event, rawParams: unknown): Promise<MediaPickUploadOutcomeDto> => {
      const meta = authorizeSender(event, ['main']);
      const params = mediaPickUploadSchema.parse(rawParams);

      const pickResult = await dialog.showOpenDialog(meta.window, {
        title: '添加媒体附件',
        properties: ['openFile', 'multiSelections'],
        filters: [
          {
            name: '图片、视频与音频',
            extensions: Object.keys(SUPPORTED_MEDIA_EXTS),
          },
        ],
      });
      if (pickResult.canceled || pickResult.filePaths.length === 0) {
        return { ok: true, cancelled: true, items: [] };
      }

      const batch = await uploadMediaFilePaths(apiClient, pickResult.filePaths, params);

      if (params.ownerType !== 'custom_record' && batch.items.length > 0 && batch.eventInstanceId) {
        emitScopedChange(batch.eventGen, batch.eventInstanceId, 'media', {
          ownerType: params.ownerType,
          ownerId: params.ownerId,
        });
      }
      return { ok: true, cancelled: false, items: batch.items, failures: batch.failures };
    },
  );

  ipcMain.handle(
    IPC_CHANNELS.MEDIA_UPLOAD_FROM_CLIPBOARD,
    async (event, rawParams: unknown): Promise<MediaBatchUploadOutcomeDto> => {
      authorizeSender(event, ['main']);
      const params = mediaUploadFromClipboardSchema.parse(rawParams);

      let extracted;
      try {
        extracted = await extractClipboardMediaEntries(clipboard);
      } catch {
        return {
          ok: false,
          code: 'CLIPBOARD_READ_FAILED',
          detail: '暂时无法读取系统剪贴板，请重试',
        };
      }

      if (extracted.kind === 'empty') {
        return { ok: true, empty: true, items: [], failures: [] };
      }

      const batch =
        extracted.kind === 'filePaths'
          ? await uploadMediaFilePaths(apiClient, extracted.paths, params)
          : await uploadMediaByteItems(apiClient, extracted.items, params);

      if (params.ownerType !== 'custom_record' && batch.items.length > 0 && batch.eventInstanceId) {
        emitScopedChange(batch.eventGen, batch.eventInstanceId, 'media', {
          ownerType: params.ownerType,
          ownerId: params.ownerId,
        });
      }
      return { ok: true, empty: false, items: batch.items, failures: batch.failures };
    },
  );

  ipcMain.handle(
    IPC_CHANNELS.MEDIA_UPLOAD_BYTES,
    async (event, rawParams: unknown): Promise<MediaBatchUploadOutcomeDto> => {
      authorizeSender(event, ['main']);
      const parsed = mediaUploadBytesSchema.safeParse(rawParams);
      if (!parsed.success) {
        return {
          ok: false,
          code: 'INVALID_MEDIA_UPLOAD',
          detail: parsed.error.issues[0]?.message ?? '媒体上传参数无效，请检查文件大小与数量限制',
        };
      }
      const params = parsed.data;
      const batch = await uploadMediaByteItems(apiClient, params.items, params);

      if (params.ownerType !== 'custom_record' && batch.items.length > 0 && batch.eventInstanceId) {
        emitScopedChange(batch.eventGen, batch.eventInstanceId, 'media', {
          ownerType: params.ownerType,
          ownerId: params.ownerId,
        });
      }
      return { ok: true, empty: false, items: batch.items, failures: batch.failures };
    },
  );

  ipcMain.handle(IPC_CHANNELS.MEDIA_DELETE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = mediaDeleteSchema.parse(rawInput);
    const res = await apiClient.deleteMedia(
      input.attachmentId,
      input.connectionGen,
      input.expectedInstanceId,
      input.stagedOnly,
    );
    if (!input.stagedOnly) emitScopedChange(res.connectionGen, res.instanceId, 'media');
    return res.result;
  });

  ipcMain.handle(IPC_CHANNELS.MEDIA_UPDATE_SORT_ORDER, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = mediaSortOrderSchema.parse(rawInput);
    const res = await apiClient.updateMediaSortOrder(
      input.attachmentId,
      input.sortOrder,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'media', {
      ownerType: res.item.owner_type,
      ownerId: res.item.owner_id,
    });
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MEDIA_UPDATE_TRANSCRIPT, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = mediaTranscriptSchema.parse(rawInput);
    const res = await apiClient.updateMediaTranscript(
      input.attachmentId,
      input.transcriptText,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'media', {
      ownerType: res.item.owner_type,
      ownerId: res.item.owner_id,
    });
    return res.item;
  });

  // ==================== Mood IPC Handlers ====================

  ipcMain.handle(IPC_CHANNELS.MOOD_LIST_ENTRIES, async (event, rawParams: unknown) => {
    authorizeSender(event, ['main']);
    const params = moodListEntriesSchema.parse(rawParams);
    return apiClient.listMoodEntries(params);
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_CREATE_ENTRY, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodCreateEntrySchema.parse(rawInput);
    const res = await apiClient.createMoodEntry(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_UPDATE_ENTRY, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodUpdateEntrySchema.parse(rawInput);
    const res = await apiClient.updateMoodEntry(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_DELETE_ENTRY, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodDeleteEntrySchema.parse(rawInput);
    const res = await apiClient.deleteMoodEntry(
      input.entryId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    if (res.result.deleted) {
      emitScopedChange(res.connectionGen, res.instanceId, 'media', {
        ownerType: 'mood_entry',
        ownerId: input.entryId,
      });
    }
    return res.result;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_LIST_WORDS, async (event) => {
    authorizeSender(event, ['main']);
    return apiClient.listMoodWords();
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_CREATE_WORD, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodCreateWordSchema.parse(rawInput);
    const res = await apiClient.createMoodWord(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_UPDATE_WORD, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodUpdateWordSchema.parse(rawInput);
    const res = await apiClient.updateMoodWord(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_REORDER_WORDS, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodReorderSchema.parse(rawInput);
    const res = await apiClient.reorderMoodWords(
      input.orderedIds,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.items;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_DELETE_WORD, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodDeleteWordSchema.parse(rawInput);
    const res = await apiClient.deleteMoodWord(
      input.wordId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.result;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_LIST_FACTORS, async (event) => {
    authorizeSender(event, ['main']);
    return apiClient.listMoodFactors();
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_CREATE_FACTOR, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodCreateFactorSchema.parse(rawInput);
    const res = await apiClient.createMoodFactor(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_UPDATE_FACTOR, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodUpdateFactorSchema.parse(rawInput);
    const res = await apiClient.updateMoodFactor(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_REORDER_FACTORS, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodReorderSchema.parse(rawInput);
    const res = await apiClient.reorderMoodFactors(
      input.orderedIds,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.items;
  });

  ipcMain.handle(IPC_CHANNELS.MOOD_DELETE_FACTOR, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = moodDeleteFactorSchema.parse(rawInput);
    const res = await apiClient.deleteMoodFactor(
      input.factorId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'mood');
    return res.result;
  });

  // ==================== Values ====================

  const idSchema = z.string().trim().min(1).max(128);
  const connGuardFields = {
    connectionGen: z.number().int().nonnegative(),
    expectedInstanceId: z.string().trim().min(1).max(128).optional(),
  };

  ipcMain.handle(IPC_CHANNELS.VALUES_GET_UNIVERSE, async (event) => {
    authorizeSender(event, ['main']);
    return apiClient.getValuesUniverse();
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_CREATE_VALUE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        keyword: z.string().trim().min(1).max(32),
        english: z.string().max(48).optional(),
        essence: z.string().max(400).optional(),
        roman: z.string().max(16).optional(),
        accent: z.string().regex(/^#[0-9A-Fa-f]{6}$/).optional(),
        halo_rgb: z.string().max(32).optional(),
        world_x: z.number().finite().optional(),
        world_y: z.number().finite().optional(),
        world_z: z.number().finite().optional(),
        mobile_x: z.number().finite().optional(),
        mobile_y: z.number().finite().optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.createCoreValue(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_UPDATE_VALUE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        valueId: idSchema,
        keyword: z.string().trim().min(1).max(32).optional(),
        english: z.string().max(48).optional(),
        essence: z.string().max(400).optional(),
        roman: z.string().max(16).optional(),
        accent: z.string().regex(/^#[0-9A-Fa-f]{6}$/).optional(),
        halo_rgb: z.string().max(32).optional(),
        world_x: z.number().finite().optional(),
        world_y: z.number().finite().optional(),
        world_z: z.number().finite().optional(),
        mobile_x: z.number().finite().optional(),
        mobile_y: z.number().finite().optional(),
        sort_order: z.number().int().nonnegative().optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.updateCoreValue(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_DELETE_VALUE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z.object({ valueId: idSchema, ...connGuardFields }).parse(rawInput);
    const res = await apiClient.deleteCoreValue(
      input.valueId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return { deleted: true };
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_CREATE_SCENARIO, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        valueId: idSchema,
        kind: z.enum(['situation', 'role']),
        context: z.string().trim().min(1).max(200),
        commitment: z.string().trim().min(1).max(400),
        practice: z.string().max(1000).optional(),
        quadrant: z.number().int().min(0).max(3).optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.createValueScenario(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_UPDATE_SCENARIO, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        scenarioId: idSchema,
        kind: z.enum(['situation', 'role']).optional(),
        context: z.string().trim().min(1).max(200).optional(),
        commitment: z.string().trim().min(1).max(400).optional(),
        practice: z.string().max(1000).optional(),
        quadrant: z.number().int().min(0).max(3).optional(),
        sort_order: z.number().int().nonnegative().optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.updateValueScenario(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_DELETE_SCENARIO, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z.object({ scenarioId: idSchema, ...connGuardFields }).parse(rawInput);
    const res = await apiClient.deleteValueScenario(
      input.scenarioId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return { deleted: true };
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_CREATE_FILAMENT, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        from_value_id: idSchema,
        to_value_id: idSchema,
        tension: z.number().min(0).max(1).optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.createValueFilament(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.VALUES_DELETE_FILAMENT, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z.object({ filamentId: idSchema, ...connGuardFields }).parse(rawInput);
    const res = await apiClient.deleteValueFilament(
      input.filamentId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'values');
    return { deleted: true };
  });

  ipcMain.handle(IPC_CHANNELS.RECORDS_LOAD, (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    return apiClient.loadRecords(recordLoadSchema.parse(rawInput ?? {}));
  });

  ipcMain.handle(IPC_CHANNELS.RECORDS_CHANGE, async (event, raw: unknown) => {
    authorizeSender(event, ['main']);
    const input = recordChangeSchema.parse(raw);
    await apiClient.changeRecord(input);
    emitScopedChange(input.connectionGen, input.expectedInstanceId, 'records');
    emitScopedChange(input.connectionGen, input.expectedInstanceId, 'media');
  });

  // ==================== Commitments ====================

  ipcMain.handle(IPC_CHANNELS.COMMITMENTS_LIST, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({ status: z.enum(['active', 'completed', 'archived']).optional() })
      .optional()
      .parse(rawInput);
    return apiClient.listCommitments(input?.status);
  });

  ipcMain.handle(IPC_CHANNELS.COMMITMENTS_CREATE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        content: z.string().trim().min(1).max(500),
        value_label: z.string().max(120).optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.createCommitment(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'commitments');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.COMMITMENTS_UPDATE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z
      .object({
        commitmentId: idSchema,
        content: z.string().trim().min(1).max(500).optional(),
        value_label: z.string().max(120).optional(),
        status: z.enum(['active', 'completed', 'archived']).optional(),
        status_note: z.string().max(300).optional(),
        ...connGuardFields,
      })
      .parse(rawInput);
    const res = await apiClient.updateCommitment(input);
    emitScopedChange(res.connectionGen, res.instanceId, 'commitments');
    return res.item;
  });

  ipcMain.handle(IPC_CHANNELS.COMMITMENTS_DELETE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = z.object({ commitmentId: idSchema, ...connGuardFields }).parse(rawInput);
    const res = await apiClient.deleteCommitment(
      input.commitmentId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'commitments');
    return { deleted: true };
  });

  ipcMain.handle(IPC_CHANNELS.SHELL_OPEN_EXTERNAL_SAFE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const { url } = openExternalSafeSchema.parse(rawInput);
    try {
      const parsed = new URL(url);
      if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
        return { opened: false, reason: `禁止打开非 HTTP(S) 链接 (${parsed.protocol})` };
      }
      await shell.openExternal(parsed.toString());
      return { opened: true };
    } catch {
      return { opened: false, reason: '链接格式无效' };
    }
  });

  ipcMain.handle(IPC_CHANNELS.WINDOW_CONFIRM_QUIT_READY, (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const parsed = quitConfirmSchema.parse(rawInput);
    onQuitConfirmed(parsed.requestId, parsed.ok, parsed.reason);
  });

  // Expose IPC_EVENTS usage check so linter knows events stay coordinated via main/index.ts.
  void IPC_EVENTS;
}
