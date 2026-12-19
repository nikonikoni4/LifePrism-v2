import { handleHomeLayout } from './homeLayout';
import { randomUUID } from 'node:crypto';
import { lstat, mkdir, stat } from 'node:fs/promises';
import { basename, extname, join } from 'node:path';
import { BrowserWindow, dialog, ipcMain, shell, type IpcMainInvokeEvent } from 'electron';
import { z } from 'zod';
import { activityCommand } from '@bridge/activity';
import { chatCommand } from '@bridge/chat';
import { settingsCommand } from '@bridge/settings';
import type { ShellPreferences } from './shellPreferences';
import { sessionTrace } from './sessionTrace';
import { IPC_CHANNELS, IPC_EVENTS, type WindowPurpose } from '@bridge/channels';
import {
  recordChangeSchema,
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
  MediaAttachmentDto,
  MediaKind,
  MediaPickUploadOutcomeDto,
} from '@bridge/types';
import type { BackendProcessManager } from './backendProcess';
import type { EmergencyDraftStore } from './draftStore';
import { LocalApiError, type LocalApiClient } from './localApiClient';

interface MediaFormatRule {
  kind: MediaKind;
  mimeType: string;
  maxBytes: number;
}

const IMAGE_MAX_BYTES = 20 * 1024 * 1024;
const AV_MAX_BYTES = 200 * 1024 * 1024;

const SUPPORTED_MEDIA_EXTS: Record<string, MediaFormatRule> = {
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

export interface RegisteredWindowMeta {
  window: BrowserWindow;
  purpose: WindowPurpose;
}

function sanitizeRendererError(err: unknown, fallback: string): string {
  if (err instanceof LocalApiError) {
    return err.message;
  }
  return fallback;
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
    if (!parsed.success) throw new Error('设置参数无效，请检查名称、地址和数值范围');
    const cmd = parsed.data;
    if (cmd.kind === 'shell') return deps.preferences.read();
    if (cmd.kind === 'sessionTrace') {
      if (!deps.preferences.read().developer) throw new Error('请先开启开发者模式');
      return sessionTrace(backend.getDataDir(), cmd, (file) => shell.showItemInFolder(file));
    }
    if (cmd.kind === 'setShell') return deps.preferences.update(cmd.key, cmd.enabled, backend);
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

      const uploaded: MediaAttachmentDto[] = [];
      const failures: Array<{ fileName: string; reason: string }> = [];
      let sortOrder = params.startSortOrder ?? 0;
      let eventGen = params.connectionGen;
      let eventInstanceId: string | null = params.expectedInstanceId ?? null;

      for (const filePath of pickResult.filePaths) {
        const fileName = basename(filePath);
        const ext = extname(filePath).replace(/^\./, '').toLowerCase();
        const rule = SUPPORTED_MEDIA_EXTS[ext];
        if (!rule) {
          failures.push({ fileName, reason: `不支持的文件格式 (.${ext || '未知'})` });
          continue;
        }
        try {
          const info = await stat(filePath);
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
            attachmentId: `att_${randomUUID().replace(/-/g, '')}`,
          });
          uploaded.push(res.item);
          eventGen = res.connectionGen;
          eventInstanceId = res.instanceId;
          sortOrder += 1;
        } catch (err) {
          failures.push({
            fileName,
            reason: sanitizeRendererError(err, '上传失败，请稍后重试'),
          });
        }
      }

      if (uploaded.length > 0 && eventInstanceId) {
        emitScopedChange(eventGen, eventInstanceId, 'media', {
          ownerType: params.ownerType,
          ownerId: params.ownerId,
        });
      }
      return { ok: true, cancelled: false, items: uploaded, failures };
    },
  );

  ipcMain.handle(IPC_CHANNELS.MEDIA_DELETE, async (event, rawInput: unknown) => {
    authorizeSender(event, ['main']);
    const input = mediaDeleteSchema.parse(rawInput);
    const res = await apiClient.deleteMedia(
      input.attachmentId,
      input.connectionGen,
      input.expectedInstanceId,
    );
    emitScopedChange(res.connectionGen, res.instanceId, 'media');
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

  ipcMain.handle(IPC_CHANNELS.RECORDS_LOAD, (event) => {
    authorizeSender(event, ['main']);
    return apiClient.loadRecords();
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
