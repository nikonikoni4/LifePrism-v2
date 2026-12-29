export const IPC_CHANNELS = {
  CHAT: 'lifeprism:chat:request',
  HOME: 'lifeprism:home',
  ACTIVITY: 'lifeprism:activity:request',
  HABITS: 'lifeprism:habits:request',
  TIME_BLOCKS: 'lifeprism:timeBlocks:request',
  SETTINGS: 'lifeprism:settings:request',
  BACKEND_GET_STATUS: 'lifeprism:backend:getStatus',
  BACKEND_GET_HEALTH: 'lifeprism:backend:getHealth',
  BACKEND_RESTART: 'lifeprism:backend:restart',

  DIARY_LIST: 'lifeprism:diary:list',
  DIARY_GET_SNAPSHOT: 'lifeprism:diary:getSnapshot',
  DIARY_SAVE: 'lifeprism:diary:save',
  DIARY_DELETE: 'lifeprism:diary:delete',
  DIARY_LIST_CONFLICTS: 'lifeprism:diary:listConflicts',
  DIARY_RESOLVE_CONFLICT: 'lifeprism:diary:resolveConflict',
  DIARY_RECONCILE_MIRROR: 'lifeprism:diary:reconcileMirror',

  DRAFT_SAVE_DIARY: 'lifeprism:draft:saveDiary',
  DRAFT_LOAD_DIARY: 'lifeprism:draft:loadDiary',
  DRAFT_CLEAR_DIARY: 'lifeprism:draft:clearDiary',
  DRAFT_LIST_DIARIES: 'lifeprism:draft:listDiaries',

  CONFLICT_INTENT_SAVE: 'lifeprism:conflictIntent:save',
  CONFLICT_INTENT_LOAD: 'lifeprism:conflictIntent:load',
  CONFLICT_INTENT_LIST: 'lifeprism:conflictIntent:list',
  CONFLICT_INTENT_CLEAR: 'lifeprism:conflictIntent:clear',

  MEDIA_LIST: 'lifeprism:media:list',
  MEDIA_PICK_AND_UPLOAD: 'lifeprism:media:pickAndUpload',
  MEDIA_UPLOAD_FROM_CLIPBOARD: 'lifeprism:media:uploadFromClipboard',
  MEDIA_UPLOAD_BYTES: 'lifeprism:media:uploadBytes',
  MEDIA_DELETE: 'lifeprism:media:delete',
  MEDIA_UPDATE_SORT_ORDER: 'lifeprism:media:updateSortOrder',
  MEDIA_UPDATE_TRANSCRIPT: 'lifeprism:media:updateTranscript',

  MOOD_LIST_ENTRIES: 'lifeprism:mood:listEntries',
  MOOD_CREATE_ENTRY: 'lifeprism:mood:createEntry',
  MOOD_UPDATE_ENTRY: 'lifeprism:mood:updateEntry',
  MOOD_DELETE_ENTRY: 'lifeprism:mood:deleteEntry',
  MOOD_LIST_WORDS: 'lifeprism:mood:listWords',
  MOOD_CREATE_WORD: 'lifeprism:mood:createWord',
  MOOD_UPDATE_WORD: 'lifeprism:mood:updateWord',
  MOOD_REORDER_WORDS: 'lifeprism:mood:reorderWords',
  MOOD_DELETE_WORD: 'lifeprism:mood:deleteWord',
  MOOD_LIST_FACTORS: 'lifeprism:mood:listFactors',
  MOOD_CREATE_FACTOR: 'lifeprism:mood:createFactor',
  MOOD_UPDATE_FACTOR: 'lifeprism:mood:updateFactor',
  MOOD_REORDER_FACTORS: 'lifeprism:mood:reorderFactors',
  MOOD_DELETE_FACTOR: 'lifeprism:mood:deleteFactor',

  VALUES_GET_UNIVERSE: 'lifeprism:values:getUniverse',
  VALUES_CREATE_VALUE: 'lifeprism:values:createValue',
  VALUES_UPDATE_VALUE: 'lifeprism:values:updateValue',
  VALUES_DELETE_VALUE: 'lifeprism:values:deleteValue',
  VALUES_CREATE_SCENARIO: 'lifeprism:values:createScenario',
  VALUES_UPDATE_SCENARIO: 'lifeprism:values:updateScenario',
  VALUES_DELETE_SCENARIO: 'lifeprism:values:deleteScenario',
  VALUES_CREATE_FILAMENT: 'lifeprism:values:createFilament',
  VALUES_DELETE_FILAMENT: 'lifeprism:values:deleteFilament',

  RECORDS_LOAD: 'lifeprism:records:load',
  RECORDS_CHANGE: 'lifeprism:records:change',
  COMMITMENTS_LIST: 'lifeprism:commitments:list',
  COMMITMENTS_CREATE: 'lifeprism:commitments:create',
  COMMITMENTS_UPDATE: 'lifeprism:commitments:update',
  COMMITMENTS_DELETE: 'lifeprism:commitments:delete',

  SHELL_OPEN_EXTERNAL_SAFE: 'lifeprism:shell:openExternalSafe',
  WINDOW_CONFIRM_QUIT_READY: 'lifeprism:window:confirmQuitReady',
} as const;

export const IPC_EVENTS = {
  CHAT_PROGRESS: 'lifeprism:chat:progress',
  BACKEND_STATUS_CHANGED: 'lifeprism:event:backendStatusChanged',
  DATA_CHANGED: 'lifeprism:event:dataChanged',
  WINDOW_FLUSH_BEFORE_QUIT: 'lifeprism:event:flushBeforeQuit',
  WINDOW_FOCUS_REVALIDATE: 'lifeprism:event:focusRevalidate',
} as const;

export type WindowPurpose = 'main';

export const MEDIA_PROTOCOL_SCHEME = 'lifeprism-media';
