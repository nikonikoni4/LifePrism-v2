import { z } from 'zod';
import type { components } from './generated/local-api';

type Api = components['schemas'];
export type Snapshot = Api['HabitSnapshot'];
export type Card = Api['HabitCard'];
export type Chain = Api['HabitChain'];
const zone = z.string().min(1).max(100);
const write = z.strictObject({
  request_id: z.uuid(),
  instance_id: z.string().min(1).max(128),
  zone,
  today: z.iso.date(),
  id: z.uuid().optional(),
  revision: z.int().nonnegative().optional(),
  action: z.enum([
    'save',
    'check',
    'undo',
    'pause',
    'resume',
    'restart',
    'backfill',
    'delete',
    'chain',
    'remove_chain',
  ]),
  profile: z
    .strictObject({
      name: z.string().trim().min(1).max(80),
      icon: z.string().min(1).max(32),
      cue: z.string().max(200),
      minimum: z.string().max(200),
      motivation: z.string().max(500),
    })
    .optional(),
  level: z.int().min(0).max(4).optional(),
  frequency: z.enum(['daily', 'workdays', 'weekend', 'custom']).optional(),
  days: z.array(z.int().min(1).max(7)).max(7).optional(),
  dates: z.array(z.iso.date()).max(6).optional(),
  confirmed: z.boolean().optional(),
  name: z.string().trim().min(1).max(80).optional(),
  anchor: z.string().trim().min(1).max(100).optional(),
  reminder: z
    .string()
    .regex(/^(?:|(?:[01]\d|2[0-3]):[0-5]\d)$/)
    .optional(),
  steps: z.array(z.uuid()).min(1).max(50).optional(),
});
export const habitsCommand = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('list'), zone }),
  z.strictObject({ kind: z.literal('write'), data: write }),
]);
export type HabitsCommand = z.infer<typeof habitsCommand>;
export type HabitInput = Omit<z.infer<typeof write>, 'request_id' | 'instance_id' | 'today' | 'zone'>;
export type HabitsRequest = (command: HabitsCommand) => Promise<Snapshot>;
