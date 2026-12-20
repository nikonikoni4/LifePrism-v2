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
// Existing v1 home cards retain their strict on-disk shapes. New modules use a
// namespaced key and bounded preference tokens, never records or nested objects.
const legacyWidget = z.discriminatedUnion('kind', [
  z.strictObject({ ...summary, kind: z.literal('diary') }),
  z.strictObject({ ...summary, kind: z.literal('mood') }),
  z.strictObject({ ...summary, kind: z.literal('principle'), source: z.enum(['values', 'commitments']) }),
  z.strictObject({ ...summary, kind: z.literal('record'), config: config.nullable() }),
  z.strictObject({ id: identifierSchema, kind: z.literal('activity'), size: z.enum(['l', 'm']) }),
]);
const extension = z.strictObject({
  id: identifierSchema,
  kind: z.custom<`${string}.${string}`>(
    (v) => typeof v === 'string' && v.length <= 96 && /^[a-z][a-z0-9-]*(\.[a-z][a-z0-9-]*)+$/.test(v),
  ),
  size: z.enum(['s', 'm', 'l']),
  options: z
    .record(z.string().regex(/^[a-z][a-zA-Z0-9]{0,31}$/), identifierSchema)
    .refine((value) => Object.keys(value).length <= 16)
    .optional(),
});
export const widgetSchema = z.union([legacyWidget, extension]);
export const canvasView = z.enum(['home', 'daily', 'weekly', 'monthly']);
export type CanvasView = z.infer<typeof canvasView>;
export const homeLayout = z.strictObject({
  version: z.literal(1),
  widgets: z.array(widgetSchema).refine((items) => {
    const unique = items.filter((w) => w.kind !== 'record' && !w.kind.includes('.'));
    return (
      new Set(items.map((w) => w.id)).size === items.length &&
      new Set(unique.map((w) => w.kind)).size === unique.length
    );
  }),
});
export const homeCommand = z.discriminatedUnion('action', [
  z.strictObject({ action: z.literal('load'), instanceId: instanceIdSchema, view: canvasView.optional() }),
  z.strictObject({
    action: z.literal('save'),
    instanceId: instanceIdSchema,
    view: canvasView.optional(),
    layout: homeLayout,
  }),
]);
export type RecordConfig = z.infer<typeof config>;
export type Widget = z.infer<typeof widgetSchema>;
export type HomeLayout = z.infer<typeof homeLayout>;
export type HomeCommand = z.infer<typeof homeCommand>;
