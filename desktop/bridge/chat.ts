import { z } from 'zod';
import type { components } from './generated/local-api';
import { canonicalUtcSchema } from './schemas';

type Api = components['schemas'];
export type ChatPage = Api['ChatPage'];
export type ChatSettings = Api['ChatSettingsResponse'];
export type Turn = Api['Turn'];
export type RecordAccess = Api['Access'];
export type RecordAction = Api['RecordAction'];
export type RecordTarget = Api['RecordTarget'];
const writeMode = z.enum(['off', 'read', 'confirm', 'direct']);
const readMode = z.enum(['off', 'read']);
const access = z.strictObject({
  diary: writeMode, mood: writeMode, custom: writeMode, activity: readMode, values: readMode,
}) satisfies z.ZodType<RecordAccess>;
const recordAction = z.strictObject({
  id: z.string(), name: z.string(), preview: z.string(),
  status: z.enum(['read', 'pending', 'saved', 'unchanged', 'cancelled', 'conflict']),
  targets: z.array(z.strictObject({
    source: z.enum(['diary', 'mood', 'custom', 'activity', 'values', 'commitment']),
    key: z.string(), day: z.string(), label: z.string(), type_id: z.string(),
  })),
}) satisfies z.ZodType<RecordAction>;

const context = { generation: z.int().nonnegative(), instance_id: z.string().min(1).max(160) };
const conversation = { ...context, session_id: z.union([z.literal('default'), z.uuid()]).optional() };
const run = z.string().regex(/^[a-zA-Z0-9_-]{1,64}$/);
const botNameSchema = z
  .string()
  .trim()
  .min(1)
  .max(24)
  .refine(
    (value) => ![...value].some((ch) => ch.charCodeAt(0) < 32 || ch.charCodeAt(0) === 127),
    '机器人名称不能包含控制字符',
  );
const agentsMdSchema = z
  .string()
  .max(32768)
  .refine((value) => !value.includes('\0'), '自定义提示词不能包含空字节');

export const chatCommand = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('history'), ...conversation, before: z.int().positive().optional() }),
  z.strictObject({ kind: z.literal('stop'), ...conversation, run_id: run }),
  z.strictObject({
    kind: z.literal('send'), ...conversation, run_id: run, revision: z.int().nonnegative(),
    question: z.string().trim().min(1).max(49152), reference: z.string().max(2048).nullable(),
    retry_of: run.nullable(), images: z.array(z.string().min(1).max(4194304)).max(4).optional(),
  }),
  z.strictObject({ kind: z.literal('decision'), ...conversation, run_id: run, action_id: run, approve: z.boolean() }),
  z.strictObject({ kind: z.literal('settings'), ...context }),
  z.strictObject({
    kind: z.literal('saveSettings'), ...context,
    bot_name: botNameSchema,
    agents_md: agentsMdSchema,
    access: access.optional(),
  }),
  z.strictObject({ kind: z.literal('openAgentDir'), ...context }),
]);
export type ChatCommand = z.infer<typeof chatCommand>;
export type Send = Extract<ChatCommand, { kind: 'send' }>;
export const chatTurn = z.strictObject({
  seq: z.int().positive(), run_id: run, created_at: canonicalUtcSchema, question: z.string(),
  reference: z.string().nullable(), answer: z.string(), error: z.string(),
  actions: z.array(recordAction).optional(),
  image_ids: z.array(z.uuid()).max(4).optional(), image_scope: z.string().optional(),
  state: z.enum(['running', 'completed', 'failed', 'interrupted', 'cancelled']),
}) satisfies z.ZodType<Turn>;
export const chatPage = z.strictObject({
  session_generation: z.int().nonnegative().default(0),
  instance_id: context.instance_id, revision: z.int().nonnegative(), bot_name: botNameSchema,
  sessions: z.record(z.string(), z.string()).optional(),
  turns: z.array(chatTurn), has_more: z.boolean(),
  target: z.strictObject({
    name: z.string(), model: z.string(), address: z.string(),
  }).nullable(),
}) satisfies z.ZodType<ChatPage>;
export const chatSettings = z.strictObject({
  instance_id: context.instance_id,
  bot_name: botNameSchema,
  agents_md: z.string(),
  agent_dir: z.string().min(1),
  access,
}) satisfies z.ZodType<ChatSettings>;
export const streamEvent = z.union([
  z.strictObject({ started: chatTurn }), z.strictObject({ delta: z.string() }),
  z.strictObject({ tool: z.string() }), z.strictObject({ result: chatTurn }),
]);
export type ChatProgress = { started: Turn } | { delta: string } | { tool: string };
export type ChatEvent = { runId: string; progress: ChatProgress };
export type OpenAgentDirResult = { opened: boolean; reason?: string };

export interface ChatBridge {
  decision(cmd: Extract<ChatCommand, { kind: 'decision' }>): Promise<Turn>;
  history(cmd: Extract<ChatCommand, { kind: 'history' }>): Promise<ChatPage>;
  stop(cmd: Extract<ChatCommand, { kind: 'stop' }>): Promise<Turn>;
  send(cmd: Send, onProgress: (event: ChatProgress) => void): Promise<Turn>;
  settings(cmd: Extract<ChatCommand, { kind: 'settings' }>): Promise<ChatSettings>;
  saveSettings(cmd: Extract<ChatCommand, { kind: 'saveSettings' }>): Promise<ChatSettings>;
  openAgentDir(cmd: Extract<ChatCommand, { kind: 'openAgentDir' }>): Promise<OpenAgentDirResult>;
}
