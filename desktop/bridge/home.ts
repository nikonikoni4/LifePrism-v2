import { z } from 'zod';
import { fieldKey, identifierSchema, instanceIdSchema } from './schemas';

const summary = { id: identifierSchema, size: z.enum(['s', 'm']) };
const binding = {
  typeId: identifierSchema,
  highlights: z
    .array(fieldKey)
    .max(2)
    .refine((keys) => new Set(keys).size === keys.length),
  days: z.union([z.literal(7), z.literal(30), z.literal(90)]),
};
const config = z.discriminatedUnion('mode', [
  z.strictObject({ ...binding, mode: z.literal('recent') }),
  z.strictObject({ ...binding, mode: z.literal('photos') }),
  z.strictObject({ ...binding, mode: z.literal('trend'), field: fieldKey }),
]);
const widget = z.discriminatedUnion('kind', [
  z.strictObject({ ...summary, kind: z.literal('diary') }),
  z.strictObject({ ...summary, kind: z.literal('mood') }),
  z.strictObject({ ...summary, kind: z.literal('principle'), source: z.enum(['values', 'commitments']) }),
  z.strictObject({ ...summary, kind: z.literal('record'), config: config.nullable() }),
  z.strictObject({ id: identifierSchema, kind: z.literal('activity'), size: z.enum(['l', 'm']) }),
]);
export const homeLayout = z.strictObject({
  version: z.literal(1),
  widgets: z.array(widget).refine((items) => {
    const unique = items.filter((w) => w.kind !== 'record');
    return (
      new Set(items.map((w) => w.id)).size === items.length &&
      new Set(unique.map((w) => w.kind)).size === unique.length
    );
  }),
});
export const homeCommand = z.discriminatedUnion('action', [
  z.strictObject({ action: z.literal('load'), instanceId: instanceIdSchema }),
  z.strictObject({ action: z.literal('save'), instanceId: instanceIdSchema, layout: homeLayout }),
]);
export type RecordConfig = z.infer<typeof config>;
export type Widget = z.infer<typeof widget>;
export type HomeLayout = z.infer<typeof homeLayout>;
export type HomeCommand = z.infer<typeof homeCommand>;
