import { contextBridge, ipcRenderer, type IpcRendererEvent } from 'electron';
import { IPC_CHANNELS, IPC_EVENTS } from '@bridge/channels';
import type { ChatEvent } from '@bridge/chat';
import type {
  BackendStatusDto,
  DataChangeEventDto,
  DesktopBridgeApi,
  QuitFlushRequestDto,
} from '@bridge/types';

function subscribe<T>(channel: string, listener: (payload: T) => void): () => void {
  const handler = (_event: IpcRendererEvent, payload: T) => {
    listener(payload);
  };
  ipcRenderer.on(channel, handler);
  return () => {
    ipcRenderer.removeListener(channel, handler);
  };
}

const api: DesktopBridgeApi = {
  chat: {
    decision: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    history: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    stop: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    settings: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    saveSettings: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    openAgentDir: (cmd) => ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd),
    async send(cmd, onProgress) {
      const unsubscribe = subscribe<ChatEvent>(IPC_EVENTS.CHAT_PROGRESS, (event) => {
        if (event.runId === cmd.run_id) onProgress(event.progress);
      });
      try {
        return await ipcRenderer.invoke(IPC_CHANNELS.CHAT, cmd);
      } finally {
        unsubscribe();
      }
    },
  },
  home: (command) => ipcRenderer.invoke(IPC_CHANNELS.HOME, command),
  activity: (command) => ipcRenderer.invoke(IPC_CHANNELS.ACTIVITY, command),
  habits: (command) => ipcRenderer.invoke(IPC_CHANNELS.HABITS, command),
  timeBlocks: (command) => ipcRenderer.invoke(IPC_CHANNELS.TIME_BLOCKS, command),
  settings: (command) => ipcRenderer.invoke(IPC_CHANNELS.SETTINGS, command),
  backend: {
    getStatus: () => ipcRenderer.invoke(IPC_CHANNELS.BACKEND_GET_STATUS),
    getHealth: () => ipcRenderer.invoke(IPC_CHANNELS.BACKEND_GET_HEALTH),
    restart: () => ipcRenderer.invoke(IPC_CHANNELS.BACKEND_RESTART),
    onStatusChanged: (listener: (status: BackendStatusDto) => void) =>
      subscribe(IPC_EVENTS.BACKEND_STATUS_CHANGED, listener),
    onDataChanged: (listener: (event: DataChangeEventDto) => void) =>
      subscribe(IPC_EVENTS.DATA_CHANGED, listener),
  },
  diary: {
    list: (params) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_LIST, params),
    getSnapshot: (date) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_GET_SNAPSHOT, date),
    save: (input) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_SAVE, input),
    delete: (input) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_DELETE, input),
    listConflicts: (params) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_LIST_CONFLICTS, params),
    resolveConflict: (conflictId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.DIARY_RESOLVE_CONFLICT, {
        conflictId,
        connectionGen,
        expectedInstanceId,
      }),
    reconcileMirror: (params) => ipcRenderer.invoke(IPC_CHANNELS.DIARY_RECONCILE_MIRROR, params),
    saveDraft: (input) => ipcRenderer.invoke(IPC_CHANNELS.DRAFT_SAVE_DIARY, input),
    loadDraft: (params) => ipcRenderer.invoke(IPC_CHANNELS.DRAFT_LOAD_DIARY, params),
    clearDraft: (params) => ipcRenderer.invoke(IPC_CHANNELS.DRAFT_CLEAR_DIARY, params),
    listDrafts: (instanceId) => ipcRenderer.invoke(IPC_CHANNELS.DRAFT_LIST_DIARIES, instanceId),
    saveConflictIntent: (intent) => ipcRenderer.invoke(IPC_CHANNELS.CONFLICT_INTENT_SAVE, intent),
    loadConflictIntent: (params) => ipcRenderer.invoke(IPC_CHANNELS.CONFLICT_INTENT_LOAD, params),
    listConflictIntents: (params) => ipcRenderer.invoke(IPC_CHANNELS.CONFLICT_INTENT_LIST, params),
    clearConflictIntent: (params) => ipcRenderer.invoke(IPC_CHANNELS.CONFLICT_INTENT_CLEAR, params),
  },
  media: {
    list: (params) => ipcRenderer.invoke(IPC_CHANNELS.MEDIA_LIST, params),
    pickAndUpload: (params) => ipcRenderer.invoke(IPC_CHANNELS.MEDIA_PICK_AND_UPLOAD, params),
    uploadFromClipboard: (params) =>
      ipcRenderer.invoke(IPC_CHANNELS.MEDIA_UPLOAD_FROM_CLIPBOARD, params),
    uploadBytes: (params) => ipcRenderer.invoke(IPC_CHANNELS.MEDIA_UPLOAD_BYTES, params),
    delete: (attachmentId, connectionGen, expectedInstanceId, stagedOnly) =>
      ipcRenderer.invoke(IPC_CHANNELS.MEDIA_DELETE, {
        stagedOnly,
        attachmentId,
        connectionGen,
        expectedInstanceId,
      }),
    updateSortOrder: (attachmentId, sortOrder, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MEDIA_UPDATE_SORT_ORDER, {
        attachmentId,
        sortOrder,
        connectionGen,
        expectedInstanceId,
      }),
    updateTranscript: (attachmentId, transcriptText, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MEDIA_UPDATE_TRANSCRIPT, {
        attachmentId,
        transcriptText,
        connectionGen,
        expectedInstanceId,
      }),
  },
  mood: {
    listEntries: (params) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_LIST_ENTRIES, params),
    createEntry: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_CREATE_ENTRY, input),
    updateEntry: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_UPDATE_ENTRY, input),
    deleteEntry: (entryId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MOOD_DELETE_ENTRY, {
        entryId,
        connectionGen,
        expectedInstanceId,
      }),
    listWords: () => ipcRenderer.invoke(IPC_CHANNELS.MOOD_LIST_WORDS),
    createWord: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_CREATE_WORD, input),
    updateWord: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_UPDATE_WORD, input),
    reorderWords: (orderedIds, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MOOD_REORDER_WORDS, {
        orderedIds,
        connectionGen,
        expectedInstanceId,
      }),
    deleteWord: (wordId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MOOD_DELETE_WORD, {
        wordId,
        connectionGen,
        expectedInstanceId,
      }),
    listFactors: () => ipcRenderer.invoke(IPC_CHANNELS.MOOD_LIST_FACTORS),
    createFactor: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_CREATE_FACTOR, input),
    updateFactor: (input) => ipcRenderer.invoke(IPC_CHANNELS.MOOD_UPDATE_FACTOR, input),
    reorderFactors: (orderedIds, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MOOD_REORDER_FACTORS, {
        orderedIds,
        connectionGen,
        expectedInstanceId,
      }),
    deleteFactor: (factorId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.MOOD_DELETE_FACTOR, {
        factorId,
        connectionGen,
        expectedInstanceId,
      }),
  },
  values: {
    getUniverse: () => ipcRenderer.invoke(IPC_CHANNELS.VALUES_GET_UNIVERSE),
    createValue: (input) => ipcRenderer.invoke(IPC_CHANNELS.VALUES_CREATE_VALUE, input),
    updateValue: (input) => ipcRenderer.invoke(IPC_CHANNELS.VALUES_UPDATE_VALUE, input),
    deleteValue: (valueId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.VALUES_DELETE_VALUE, {
        valueId,
        connectionGen,
        expectedInstanceId,
      }),
    createScenario: (input) => ipcRenderer.invoke(IPC_CHANNELS.VALUES_CREATE_SCENARIO, input),
    updateScenario: (input) => ipcRenderer.invoke(IPC_CHANNELS.VALUES_UPDATE_SCENARIO, input),
    deleteScenario: (scenarioId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.VALUES_DELETE_SCENARIO, {
        scenarioId,
        connectionGen,
        expectedInstanceId,
      }),
    createFilament: (input) => ipcRenderer.invoke(IPC_CHANNELS.VALUES_CREATE_FILAMENT, input),
    deleteFilament: (filamentId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.VALUES_DELETE_FILAMENT, {
        filamentId,
        connectionGen,
        expectedInstanceId,
      }),
  },
  records: {
    load: (options) => ipcRenderer.invoke(IPC_CHANNELS.RECORDS_LOAD, options),
    change: (input) => ipcRenderer.invoke(IPC_CHANNELS.RECORDS_CHANGE, input),
  },
  commitments: {
    list: (status) => ipcRenderer.invoke(IPC_CHANNELS.COMMITMENTS_LIST, { status }),
    create: (input) => ipcRenderer.invoke(IPC_CHANNELS.COMMITMENTS_CREATE, input),
    update: (input) => ipcRenderer.invoke(IPC_CHANNELS.COMMITMENTS_UPDATE, input),
    delete: (commitmentId, connectionGen, expectedInstanceId) =>
      ipcRenderer.invoke(IPC_CHANNELS.COMMITMENTS_DELETE, {
        commitmentId,
        connectionGen,
        expectedInstanceId,
      }),
  },
  shell: {
    openExternalSafe: (url) => ipcRenderer.invoke(IPC_CHANNELS.SHELL_OPEN_EXTERNAL_SAFE, { url }),
  },
  window: {
    onFlushBeforeQuit: (listener: (req: QuitFlushRequestDto) => void) =>
      subscribe(IPC_EVENTS.WINDOW_FLUSH_BEFORE_QUIT, listener),
    confirmQuitReady: (requestId, ok, reason) =>
      ipcRenderer.invoke(IPC_CHANNELS.WINDOW_CONFIRM_QUIT_READY, { requestId, ok, reason }),
    onFocusRevalidate: (listener: () => void) => {
      const handler = () => listener();
      ipcRenderer.on(IPC_EVENTS.WINDOW_FOCUS_REVALIDATE, handler);
      return () => {
        ipcRenderer.removeListener(IPC_EVENTS.WINDOW_FOCUS_REVALIDATE, handler);
      };
    },
  },
};

contextBridge.exposeInMainWorld('lifeprism', api);
