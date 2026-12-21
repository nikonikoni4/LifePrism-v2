import { z } from 'zod';
import type { components } from './generated/local-api';

type Api = components['schemas'];
export type TimeBlockDto = Api['TimeBlockDTO'];
export type TimeBlockListDto = Api['TimeBlockListResponse'];

const blockId = z.string().regex(/^[a-zA-Z0-9_-]{1,128}$/);
const epochMs = z.int().min(0).max(253402300799999);
const hexColor = z.string().regex(/^#[0-9a-fA-F]{6}$/);
const isoTimestamp = z.string().min(10).max(64);
const occFields = {
  expected_state: z.enum(['absent', 'active', 'deleted']).optional(),
  expected_sync_seq: z.int().min(0).optional(),
  expected_instance_id: z.string().min(1).max(128).optional(),
};

export const timeBlocksCommand = z.discriminatedUnion('kind', [
  z.strictObject({
    kind: z.literal('list'),
    data: z.strictObject({
      start: epochMs,
      end: epochMs,
    }),
  }),
  z.strictObject({
    kind: z.literal('create'),
    data: z.strictObject({
      content: z.string().trim().min(1).max(200),
      started_at: isoTimestamp,
      ended_at: isoTimestamp,
      color: hexColor,
    }),
  }),
  z.strictObject({
    kind: z.literal('update'),
    data: z.strictObject({
      id: blockId,
      content: z.string().trim().min(1).max(200).optional(),
      started_at: isoTimestamp.optional(),
      ended_at: isoTimestamp.optional(),
      color: hexColor.optional(),
      ...occFields,
    }),
  }),
  z.strictObject({
    kind: z.literal('remove'),
    data: z.strictObject({
      id: blockId,
      ...occFields,
    }),
  }),
]);

export type TimeBlocksCommand = z.infer<typeof timeBlocksCommand>;

type Results = {
  list: TimeBlockListDto;
  create: TimeBlockDto;
  update: TimeBlockDto;
  remove: null;
};

export type TimeBlocksRequest = <C extends TimeBlocksCommand>(
  command: C,
) => Promise<Results[C['kind']]>;
