import { z } from 'zod';
import type { components } from './generated/local-api';
import { canonicalUtcSchema } from './schemas';

type Api = components['schemas'];
export type ChatPage = Api['ChatPage'];
export type Turn = Api['Turn'];

const context = { generation: z.int().nonnegative(), instance_id: z.string().min(1).max(160) };
const run = z.string().regex(/^[a-zA-Z0-9_-]{1,64}$/);
export const chatCommand = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('history'), ...context, before: z.int().positive().optional() }),
  z.strictObject({ kind: z.literal('stop'), ...context, run_id: run }),
  z.strictObject({
    kind: z.literal('send'), ...context, run_id: run, revision: z.int().nonnegative(),
    question: z.string().trim().min(1).max(49152), reference: z.string().max(2048).nullable(),
    retry_of: run.nullable(),
  }),
]);
export type ChatCommand = z.infer<typeof chatCommand>;
export type Send = Extract<ChatCommand, { kind: 'send' }>;
export const chatTurn = z.strictObject({
  seq: z.int().positive(), run_id: run, created_at: canonicalUtcSchema, question: z.string(),
  reference: z.string().nullable(), answer: z.string(), error: z.string(),
  state: z.enum(['running', 'completed', 'failed', 'interrupted', 'cancelled']),
}) satisfies z.ZodType<Turn>;
export const chatPage = z.strictObject({
  instance_id: context.instance_id, revision: z.int().nonnegative(), turns: z.array(chatTurn),
  has_more: z.boolean(), target: z.strictObject({
    name: z.string(), model: z.string(), address: z.string(),
  }).nullable(),
}) satisfies z.ZodType<ChatPage>;
export const streamEvent = z.union([
  z.strictObject({ started: chatTurn }), z.strictObject({ delta: z.string() }),
  z.strictObject({ result: chatTurn }),
]);
export type ChatProgress = { started: Turn } | { delta: string };
export type ChatEvent = { runId: string; progress: ChatProgress };

export interface ChatBridge {
  history(cmd: Extract<ChatCommand, { kind: 'history' }>): Promise<ChatPage>;
  stop(cmd: Extract<ChatCommand, { kind: 'stop' }>): Promise<Turn>;
  send(cmd: Send, onProgress: (event: ChatProgress) => void): Promise<Turn>;
}
