import { z } from 'zod';

export const DIARY_MAX_CONTENT_CHARS = 500_000;
export const DRAFT_MAX_CONTENT_CHARS = 600_000;

export function isValidLocalCalendarDate(raw: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(raw)) return false;
  const parts = raw.split('-').map(Number);
  const year = parts[0] ?? 0;
  const month = parts[1] ?? 0;
  const day = parts[2] ?? 0;
  const probe = new Date(year, month - 1, day);
  return probe.getFullYear() === year && probe.getMonth() === month - 1 && probe.getDate() === day;
}

export const localDateSchema = z
  .string()
  .regex(/^\d{4}-\d{2}-\d{2}$/, '日期必须为 YYYY-MM-DD 格式')
  .refine(isValidLocalCalendarDate, '日期必须是合法的公历日期');

const CANONICAL_UTC_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$/;
const OFFSET_ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/;

function isValidIsoInstant(raw: string): boolean {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/.exec(raw);
  if (!match) return false;
  const y = Number(match[1]);
  const m = Number(match[2]);
  const d = Number(match[3]);
  const hh = Number(match[4]);
  const mm = Number(match[5]);
  const ss = Number(match[6]);
  if (hh > 23 || mm > 59 || ss > 59) return false;
  const cal = new Date(Date.UTC(y, m - 1, d));
  if (cal.getUTCFullYear() !== y || cal.getUTCMonth() !== m - 1 || cal.getUTCDate() !== d) {
    return false;
  }
  return !Number.isNaN(Date.parse(raw));
}

export const canonicalUtcSchema = z
  .string()
  .regex(CANONICAL_UTC_RE, '时间戳必须为规范 27 字节 UTC 格式 (YYYY-MM-DDTHH:MM:SS.ffffffZ)')
  .refine(isValidIsoInstant, '时间戳必须是合法的 UTC 时刻');

export const resourceStateSchema = z.enum(['absent', 'active', 'deleted']);

export const mirrorStatusSchema = z.enum(['synced', 'pending_retry', 'needs_review', 'disabled']);

export const mediaKindSchema = z.enum(['image', 'video', 'audio', 'file']);

export const safeNonNegIntSchema = z
  .number()
  .int()
  .min(0)
  .max(Number.MAX_SAFE_INTEGER);

export const identifierSchema = z
  .string()
  .min(1)
  .max(128)
  .regex(/^[A-Za-z0-9._:-]+$/, '非法标识符');

// Matches backend InstanceId (`<device_prefix>#<12hex>`): printable non-whitespace ASCII (0x21-0x7E).
export const instanceIdSchema = z
  .string()
  .min(1)
  .max(128)
  .regex(/^[\x21-\x7E]+$/, '非法实例标识符');

export const diaryListParamsSchema = z
  .object({
    startDate: localDateSchema.optional(),
    endDate: localDateSchema.optional(),
    keyword: z.string().max(200).optional(),
  })
  .optional();

export const diarySaveRequestSchema = z.object({
  date: localDateSchema,
  contentMd: z.string().max(DIARY_MAX_CONTENT_CHARS),
  expectedState: resourceStateSchema,
  expectedSyncSeq: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema,
  connectionGen: safeNonNegIntSchema,
});

export const diaryDeleteRequestSchema = z.object({
  date: localDateSchema,
  expectedState: resourceStateSchema,
  expectedSyncSeq: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema,
  connectionGen: safeNonNegIntSchema,
});

export const diaryListConflictsSchema = z
  .object({
    diaryDate: localDateSchema.optional(),
    unresolvedOnly: z.boolean().optional(),
  })
  .optional();

export const resolveConflictSchema = z.object({
  conflictId: identifierSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const reconcileMirrorSchema = z
  .object({
    date: localDateSchema.optional(),
    force: z.boolean().optional(),
    connectionGen: safeNonNegIntSchema.optional(),
    expectedInstanceId: instanceIdSchema.optional(),
  })
  .optional();

export const diaryDraftSaveSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
  sessionId: identifierSchema,
  revision: safeNonNegIntSchema,
  contentMd: z.string().max(DRAFT_MAX_CONTENT_CHARS),
  baseState: resourceStateSchema,
  baseSyncSeq: safeNonNegIntSchema,
  supersedeSessionId: identifierSchema.optional(),
  forceOverwrite: z.boolean().optional(),
});

export const diaryDraftLookupSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
});

export const diaryDraftClearSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
  sessionId: identifierSchema.optional(),
  maxRevision: safeNonNegIntSchema.optional(),
  force: z.boolean().optional(),
});

export const diaryConflictIntentSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
  conflictId: identifierSchema,
  conflictContentHash: z.string().min(1).max(128),
  action: z.enum(['keep_current', 'overwrite', 'append']),
  baseState: resourceStateSchema,
  baseSyncSeq: safeNonNegIntSchema,
  targetContentMd: z.string().max(DIARY_MAX_CONTENT_CHARS),
  targetContentHash: z.string().min(1).max(128),
  stage: z.enum(['planned', 'main_confirmed']),
  confirmedSyncSeq: safeNonNegIntSchema.nullable(),
});

export const diaryConflictIntentLookupSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
  conflictId: identifierSchema,
});

export const diaryConflictIntentListSchema = z.object({
  instanceId: instanceIdSchema,
  date: localDateSchema,
});

export const mediaOwnerTypeSchema = z.enum(['diary', 'mood_entry', 'custom_record']);

export const mediaOwnerSchema = z.object({
  ownerType: mediaOwnerTypeSchema,
  ownerId: z.string().min(1).max(128).optional(),
  ownerIds: z.array(z.string().min(1).max(128)).max(500).optional(),
  includeDeleted: z.boolean().optional(),
});

export const recordLoadSchema = z.object({
  startTime: z.string().min(1).max(64).optional(),
  endTime: z.string().min(1).max(64).optional(),
  entryId: z.string().regex(/^[a-zA-Z0-9_-]{1,128}$/).optional(),
});

export const MEDIA_UPLOAD_BYTES_MAX_FILES = 20;
export const MEDIA_UPLOAD_IMAGE_MAX_BYTES = 20 * 1024 * 1024;
export const MEDIA_UPLOAD_AV_BYTES_MAX_BYTES = 50 * 1024 * 1024;
const MEDIA_UPLOAD_BYTES_HARD_CAP = 64 * 1024 * 1024;

export const mediaPickUploadSchema = z.object({
  ownerType: mediaOwnerTypeSchema,
  ownerId: z.string().min(1).max(128),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
  startSortOrder: safeNonNegIntSchema.optional(),
});

export const mediaUploadFromClipboardSchema = mediaPickUploadSchema;

export const mediaUploadBytesItemSchema = z.object({
  fileName: z.string().trim().min(1).max(255),
  mimeType: z.string().trim().min(1).max(128).optional(),
  bytes: z
    .instanceof(Uint8Array)
    .refine((value) => value.byteLength <= MEDIA_UPLOAD_BYTES_HARD_CAP, '单个文件体积超出粘贴/拖拽上限'),
});

export const mediaUploadBytesSchema = z.object({
  ownerType: mediaOwnerTypeSchema,
  ownerId: z.string().min(1).max(128),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
  startSortOrder: safeNonNegIntSchema.optional(),
  items: z.array(mediaUploadBytesItemSchema).min(1).max(MEDIA_UPLOAD_BYTES_MAX_FILES),
});

export const mediaDeleteSchema = z.object({
  stagedOnly: z.boolean().optional(),
  attachmentId: identifierSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const mediaSortOrderSchema = z.object({
  attachmentId: identifierSchema,
  sortOrder: safeNonNegIntSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const mediaTranscriptSchema = z.object({
  attachmentId: identifierSchema,
  transcriptText: z.string().max(200_000).nullable(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const MOOD_MAX_CONTENT_CHARS = 50_000;

export const moodScoreSchema = z.number().int().min(0).max(100);
export const moodLexiconNameSchema = z.string().trim().min(1).max(32);
export const moodHexColorSchema = z.string().regex(/^#[0-9a-fA-F]{6}$/, '颜色格式必须为 #rrggbb');
export const moodIconNameSchema = z.string().regex(/^[A-Za-z0-9_-]{1,32}$/, '图标名称不合法');
export const isoTimestampSchema = z
  .string()
  .regex(OFFSET_ISO_RE, '时间戳必须为带时区偏移的 ISO-8601 格式 (Z 或 ±HH:MM)')
  .refine(isValidIsoInstant, '时间戳必须是合法的 ISO-8601 时刻');

export const moodListEntriesSchema = z
  .object({
    startTime: isoTimestampSchema.optional(),
    endTime: isoTimestampSchema.optional(),
    keyword: z.string().max(200).optional(),
    moodWord: z.string().max(64).optional(),
    factor: z.string().max(64).optional(),
  })
  .optional();

export const moodCreateEntrySchema = z.object({
  id: identifierSchema.optional(),
  score: moodScoreSchema,
  moodWords: z.array(moodLexiconNameSchema).max(50).optional(),
  factors: z.array(moodLexiconNameSchema).max(50).optional(),
  content: z.string().max(MOOD_MAX_CONTENT_CHARS).optional(),
  occurredAt: isoTimestampSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodUpdateEntrySchema = z.object({
  entryId: identifierSchema,
  score: moodScoreSchema.optional(),
  moodWords: z.array(moodLexiconNameSchema).max(50).optional(),
  factors: z.array(moodLexiconNameSchema).max(50).optional(),
  content: z.string().max(MOOD_MAX_CONTENT_CHARS).optional(),
  occurredAt: isoTimestampSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodDeleteEntrySchema = z.object({
  entryId: identifierSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodCreateWordSchema = z.object({
  name: moodLexiconNameSchema,
  icon: moodIconNameSchema.optional(),
  color: moodHexColorSchema.optional(),
  suggestedScore: moodScoreSchema.optional(),
  sortOrder: safeNonNegIntSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodUpdateWordSchema = z.object({
  wordId: identifierSchema,
  name: moodLexiconNameSchema.optional(),
  icon: moodIconNameSchema.optional(),
  color: moodHexColorSchema.optional(),
  suggestedScore: moodScoreSchema.optional(),
  sortOrder: safeNonNegIntSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodDeleteWordSchema = z.object({
  wordId: identifierSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodCreateFactorSchema = z.object({
  name: moodLexiconNameSchema,
  sortOrder: safeNonNegIntSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodUpdateFactorSchema = z.object({
  factorId: identifierSchema,
  name: moodLexiconNameSchema.optional(),
  sortOrder: safeNonNegIntSchema.optional(),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodDeleteFactorSchema = z.object({
  factorId: identifierSchema,
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const moodReorderSchema = z.object({
  orderedIds: z.array(identifierSchema).max(500),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema.optional(),
});

export const openExternalSafeSchema = z.object({
  url: z.string().min(1).max(2048),
});

export const quitConfirmSchema = z.object({
  requestId: identifierSchema,
  ok: z.boolean(),
  reason: z.string().max(500).optional(),
});

// Runtime validation schemas for critical Local API responses (CT-03)
export const backendHealthResponseSchema = z.object({
  status: z.string().min(1),
  instance_id: instanceIdSchema,
  current_sync_seq: safeNonNegIntSchema,
  sync_revisions: z.record(z.string(), safeNonNegIntSchema).default({}),
  registered_tables: z.array(z.string()),
  mirror_enabled: z.boolean(),
  mirror_pending_count: safeNonNegIntSchema,
  mirror_review_count: safeNonNegIntSchema,
  mirror_errors: z.record(z.string(), z.string()),
});

export const diaryEntryResponseSchema = z.object({
  date: localDateSchema,
  content_md: z.string(),
  content_hash: z.string(),
  word_count: safeNonNegIntSchema,
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
  updated_by: z.string(),
  sync_seq: safeNonNegIntSchema,
  instance_id: instanceIdSchema,
});

export const diarySaveResponseSchema = diaryEntryResponseSchema.extend({
  mirror_status: mirrorStatusSchema,
  mirror_error_code: z.string().nullable().optional(),
  mirror_error: z.string().nullable().optional(),
});

export const diaryDeleteResponseSchema = z.object({
  date: localDateSchema,
  deleted: z.boolean(),
  resource_state: resourceStateSchema,
  sync_seq: safeNonNegIntSchema,
  instance_id: instanceIdSchema,
  deleted_at: canonicalUtcSchema.nullable().optional(),
  mirror_status: mirrorStatusSchema,
  mirror_error_code: z.string().nullable().optional(),
  mirror_error: z.string().nullable().optional(),
});

export const occConflictResponseSchema = z.object({
  resource_type: z.string(),
  resource_id: z.string(),
  instance_id: instanceIdSchema,
  expected_state: resourceStateSchema,
  expected_sync_seq: safeNonNegIntSchema,
  expected_instance_id: instanceIdSchema,
  current_state: resourceStateSchema,
  current_sync_seq: safeNonNegIntSchema,
  deleted_at: canonicalUtcSchema.nullable(),
  latest: diaryEntryResponseSchema.nullable(),
});

export const diaryConflictCopyResponseSchema = z.object({
  id: identifierSchema,
  diary_date: localDateSchema,
  content_md: z.string(),
  content_hash: z.string(),
  source_device: z.string(),
  source_device_label: z.string().nullable().optional(),
  source_updated_at: canonicalUtcSchema,
  resolved_at: canonicalUtcSchema.nullable(),
  is_resolved: z.boolean(),
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
});

export const mediaAttachmentResponseSchema = z.object({
  id: identifierSchema,
  owner_type: z.string(),
  owner_id: z.string(),
  sha256: z.string(),
  media_kind: mediaKindSchema,
  ext: z.string(),
  mime_type: z.string(),
  size_bytes: safeNonNegIntSchema,
  sort_order: safeNonNegIntSchema,
  transcript_text: z.string().nullable(),
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
  updated_by: z.string(),
  deleted_at: canonicalUtcSchema.nullable(),
  sync_seq: safeNonNegIntSchema,
});

export const moodEntryResponseSchema = z.object({
  id: identifierSchema,
  score: moodScoreSchema,
  mood_words: z.array(z.string()),
  factors: z.array(z.string()),
  content: z.string(),
  occurred_at: canonicalUtcSchema,
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
  updated_by: z.string(),
  sync_seq: safeNonNegIntSchema,
});

export const moodWordResponseSchema = z.object({
  id: identifierSchema,
  name: z.string(),
  icon: z.string(),
  color: z.string(),
  suggested_score: moodScoreSchema,
  sort_order: safeNonNegIntSchema,
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
  sync_seq: safeNonNegIntSchema,
});

export const moodFactorResponseSchema = z.object({
  id: identifierSchema,
  name: z.string(),
  sort_order: safeNonNegIntSchema,
  created_at: canonicalUtcSchema,
  updated_at: canonicalUtcSchema,
  sync_seq: safeNonNegIntSchema,
});

export const moodDeleteResponseSchema = z.object({
  id: identifierSchema,
  deleted: z.boolean(),
});

const recordGuard = {
  id: z.string().regex(/^[a-zA-Z0-9_-]{1,128}$/),
  connectionGen: safeNonNegIntSchema,
  expectedInstanceId: instanceIdSchema,
  syncSeq: safeNonNegIntSchema,
};
export const fieldKey = z.string().regex(/^[a-z][a-z0-9_]{0,63}$/);
export const recordChangeSchema = z.discriminatedUnion('action', [
  z.strictObject({
    ...recordGuard,
    action: z.literal('type'),
    data: z.strictObject({
      name: z.string().trim().min(1).max(60),
      description: z.string().max(500),
      icon: z.string().regex(/^[a-zA-Z]{1,32}$/),
      color: z.string().regex(/^#[a-fA-F0-9]{6}$/),
      archived: z.boolean(),
      sort_order: safeNonNegIntSchema.max(2147483647),
      fields: z.array(z.strictObject({
        field_key: fieldKey,
        display_name: z.string().trim().min(1).max(60),
        kind: z.enum(['text', 'integer', 'float']),
        unit: z.string().max(20),
        active: z.boolean(),
        highlight: z.boolean(),
      })),
    }),
  }),
  z.strictObject({
    ...recordGuard,
    action: z.literal('entry'),
    data: z.strictObject({
      type_id: identifierSchema,
      occurred_at: isoTimestampSchema,
      content_md: z.string().max(100000),
      value_snapshot: z.string().max(1000),
      fields: z.record(fieldKey, z.union([z.string(), z.number()])),
    }),
    remove: z.array(identifierSchema),
    media_order: z.array(identifierSchema),
    transcripts: z.record(identifierSchema, z.string()),
  }),
  z.strictObject({
    ...recordGuard,
    action: z.literal('delete'),
    collection: z.enum(['entries', 'types']),
    syncSeq: safeNonNegIntSchema.min(1),
  }),
]);
