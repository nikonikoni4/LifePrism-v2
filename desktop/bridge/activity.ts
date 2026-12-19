import { z } from 'zod';
import type { components } from './generated/local-api';
type Api = components['schemas'];
export type ActivityEntry = Api['ActivityEntry'];
export type Category = Api['ActivityCategory'];
export type Mapping = Api['ActivityMapping'];
export type Destination = Api['Destination'];

const key = z.string().min(1).max(128);
const ids = z.array(key).min(1).max(200);
const keys = z
  .array(z.strictObject({ app: z.string().min(1).max(780), title: z.string().max(12288) }))
  .min(1)
  .max(200);
const target = z.strictObject({ category_id: key, subcategory_id: key.nullable() });
const page = {
  search: z.string().max(256),
  offset: z.int().min(0).max(2147483647),
  limit: z.int().min(1).max(1000),
};
const time = z.int().min(0).max(253402300799999);
const syncRange = z.strictObject({ start: time.nullable(), end: time.nullable() });
export const activityCommand = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('categories') }),
  z.strictObject({
    kind: z.literal('saveCategory'),
    data: z.strictObject({
      id: key.nullable(),
      parent_id: key.nullable(),
      name: z.string().trim().min(1).max(80),
      color: z.string().regex(/^#[a-fA-F0-9]{6}$/),
      enabled: z.boolean(),
    }),
  }),
  z.strictObject({
    kind: z.literal('removeCategory'),
    data: z.strictObject({ id: key, target: target.nullable() }),
  }),
  z.strictObject({
    kind: z.literal('logs'),
    data: z.strictObject({
      ...page,
      activity_id: key.optional(),
      start: time,
      end: time,
      order: z.enum(['oldest', 'recent', 'longest', 'shortest']),
      category: z.string().max(128).nullable(),
      sub: key.nullable(),
    }),
  }),
  z.strictObject({
    kind: z.literal('labels'),
    data: z.strictObject({ ids, target, remember: z.boolean(), sync: syncRange.optional() }),
  }),
  z.strictObject({ kind: z.literal('remove'), data: z.strictObject({ ids }) }),
  z.strictObject({
    kind: z.literal('mappings'),
    data: z.strictObject({ ...page, mode: z.enum(['all', 'multi', 'single']) }),
  }),
  z.strictObject({
    kind: z.literal('editMappings'),
    data: z.strictObject({ keys, target, sync: syncRange.optional() }),
  }),
  z.strictObject({ kind: z.literal('removeMappings'), data: z.strictObject({ keys }) }),
]);
export type ActivityCommand = z.infer<typeof activityCommand>;
type Results = {
  categories: Category[];
  saveCategory: string;
  removeCategory: null;
  logs: Api['ActivityPage'];
  labels: null;
  remove: null;
  mappings: Api['MappingPage'];
  editMappings: null;
  removeMappings: null;
};
export type ActivityRequest = <C extends ActivityCommand>(command: C) => Promise<Results[C['kind']]>;
