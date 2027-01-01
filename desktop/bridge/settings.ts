import { z } from 'zod';
import type { components } from './generated/local-api';

type Api = components['schemas'];
export type Provider = Api['ProviderConfig'];
export type Model = Api['ModelConfig'];
export type Binding = Api['ModelRef'];
export type Configuration = Api['ModelsConfig'];
export type ModelSnapshot = Api['ModelSnapshot'];
export type Capture = Api['CaptureSettings'];
export type Classification = Api['ClassificationSettings'];
export type MonitorPage = Api['MonitorPage'];
export type SyncRequestStatus = Api['SyncRequestStatus'];
export type ShellOptions = {
  developer: boolean;
  transfer: boolean;
  tray: boolean;
  sync: boolean;
  mirror: boolean;
  autostart: boolean;
  canAutostart: boolean;
};
export type SyncProbeStage =
  | 'host_failed'
  | 'host_ready_no_peers'
  | 'host_ready_awaiting_peer'
  | 'peer_verified';

export type SyncProbeResult = {
  ok: boolean;
  stage: SyncProbeStage;
  latencyMs: number;
  url: string | null;
  port: number | null;
  fingerprintMatched: boolean;
  mdnsActive: boolean;
  peerCount: number;
  verifiedPeerName: string | null;
  verifiedPeerIp: string | null;
  verifiedAt: string | null;
  checkedAt: string;
  message: string;
};

const id = z.string().regex(/^[a-zA-Z0-9_-]{1,64}$/);
export const transferStatus = z.strictObject({
  grant_id: id,
  state: z.enum(['pending', 'expired', 'revoked', 'declined', 'claimed', 'imported', 'changed', 'failed']),
  remaining_seconds: z.int().nonnegative(),
}) satisfies z.ZodType<Api['TransferStatus']>;
const name = z.string().trim().min(1).max(160);
const model = z.strictObject({
  name,
  temperature: z.number().min(0).max(2).nullable(),
  max_tokens: z.int().min(1).max(131072),
});
const provider = z.strictObject({
  id,
  name,
  adapter: z.enum(['openai', 'anthropic', 'custom']),
  base_url: z.string().min(1).max(1024),
  models: z.array(model).max(256),
  timeout: z.int().min(1).max(120),
  retries: z.int().min(0).max(3),
});
const ref = z.strictObject({ provider_id: id, model: name }).nullable();
const revision = {
  instance_id: z.string().min(1),
  revision: z.int().nonnegative(),
  credential: z
    .strictObject({ provider_id: id, key: z.string().min(1).max(1024).nullable() })
    .nullable(),
};
const config = z.strictObject({
  providers: z.array(provider).max(32),
  default_model: ref,
  classification_model: ref,
});
const transferRef = {
  id: z.string().regex(/^[a-f0-9]{32}$/),
  thread: z.string().regex(/^[a-f0-9]{64}$/),
};
const offset = z.int().min(0).max(8 * 1024 * 1024);
export const settingsCommand = z.discriminatedUnion('kind', [
  z.strictObject({
    kind: z.literal('personalTransfer'),
    data: z.discriminatedUnion('op', [
      z.strictObject({ op: z.literal('list') }),
      z.strictObject({ op: z.literal('sync'), thread: transferRef.thread }),
      z.strictObject({
        op: z.literal('copyImage'),
        png: z.instanceof(Uint8Array).refine(bytes => bytes.byteLength >= 24 && bytes.byteLength <= 32 * 1024 * 1024),
      }),
      z.strictObject({ op: z.literal('retry'), ...transferRef }),
      z.strictObject({ op: z.literal('read'), ...transferRef, offset }),
      z.strictObject({
        op: z.literal('push'), ...transferRef, offset,
        kind: z.enum(['text', 'image', 'file']), name: z.string().max(255),
        created: z.int().positive(), total: offset.positive(),
        digest: z.string().regex(/^[a-f0-9]{64}$/),
        data: z.string().min(1).max(512 * 1024),
      }),
    ]),
  }),
  z.strictObject({ kind: z.literal('models') }),
  z.strictObject({ kind: z.literal('save'), data: z.strictObject({ ...revision, config }) }),
  z.strictObject({
    kind: z.literal('probe'),
    data: z.strictObject({
      ...revision,
      provider,
      model: name.nullable(),
      action: z.enum(['test', 'list']),
    }),
  }),
  z.strictObject({ kind: z.literal('shell') }),
  z.strictObject({
    kind: z.literal('sessionTrace'),
    id: z.uuid(),
    turn: z.int().positive(),
    action: z.enum(['read', 'reveal']),
  }),
  z.strictObject({
    kind: z.literal('setShell'),
    key: z.enum(['sync', 'mirror', 'tray', 'autostart', 'developer', 'transfer']),
    enabled: z.boolean(),
  }),
  z.strictObject({
    kind: z.literal('monitor'),
    data: z.strictObject({
      start: z.int().nonnegative(),
      end: z.int().nonnegative(),
      model: name.nullable(),
      tool: z.string().min(1).max(128).nullable(),
      offset: z.int().min(0).max(2147483647),
      limit: z.int().min(1).max(50),
    }),
  }),
  z.strictObject({ kind: z.literal('capture') }),
  z.strictObject({ kind: z.literal('classification') }),
  z.strictObject({
    kind: z.literal('classificationMonitor'),
    data: z.strictObject({
      start: z.int().nonnegative(),
      end: z.int().nonnegative(),
      offset: z.int().min(0).max(2147483647),
      limit: z.int().min(1).max(50),
      trigger: z.enum(['manual', 'auto']).nullable(),
      status: z.enum(['success', 'failed', 'partial', 'skipped']).nullable(),
    }),
  }),
  z.strictObject({ kind: z.literal('classificationDetail'), data: z.strictObject({ id: z.uuid() }) }),
  z.strictObject({
    kind: z.literal('setClassificationTrace'),
    data: z.strictObject({ enabled: z.boolean() }),
  }),
  z.strictObject({
    kind: z.literal('revealClassificationTrace'),
    id: z.uuid(),
    started: z.iso.datetime(),
  }),
  z.strictObject({ kind: z.literal('runClassification') }),
  z.strictObject({ kind: z.literal('retryClassification') }),
  z.strictObject({
    kind: z.literal('setClassification'),
    data: z.strictObject({
      enabled: z.boolean(),
      interval_minutes: z.int().min(1).max(1440),
      minimum_seconds: z.int().min(1).max(3600),
      long_seconds: z.int().min(1).max(86400),
      multipurpose: z.array(name).max(128),
    }),
  }),
  z.strictObject({
    kind: z.literal('setCapture'),
    data: z.strictObject({
      enabled: z.boolean(),
      interval: z.int().min(1).max(10),
      idle_seconds: z.int().min(1).max(86400),
    }),
  }),
  z.strictObject({ kind: z.literal('storage') }),
  z.strictObject({ kind: z.literal('device') }),
  z.strictObject({
    kind: z.literal('setDeviceName'),
    data: z.strictObject({
      device_name: z.string().trim().min(1).max(64),
    }),
  }),
  z.strictObject({ kind: z.literal('host') }),
  z.strictObject({ kind: z.literal('network') }),
  z.strictObject({ kind: z.literal('peers') }),
  z.strictObject({
    kind: z.literal('authorizeProviders'),
    data: z.strictObject({
      peer_id: id,
      instance_id: revision.instance_id,
      revision: revision.revision,
      provider_ids: z.array(id).min(1).max(32).refine((ids) => new Set(ids).size === ids.length),
      include_keys: z.boolean(),
    }),
  }),
  z.strictObject({ kind: z.literal('transferStatus'), peer: id }),
  z.strictObject({
    kind: z.literal('revokeTransfer'),
    data: z.strictObject({ peer_id: id, grant_id: id }),
  }),
  z.strictObject({ kind: z.literal('history') }),
  z.strictObject({ kind: z.literal('revoke'), peer: z.string().regex(/^[a-zA-Z0-9_#-]{1,128}$/) }),
  z.strictObject({ kind: z.literal('pair'), address: z.string().min(1).max(128) }),
  z.strictObject({ kind: z.literal('probeSync'), address: z.string().min(1).max(128).optional() }),
  z.strictObject({
    kind: z.literal('s3'),
    action: z.enum(["status","config","probe","recovery-key","init","join","sync","snapshot","restore","backup-verify","prepare-retirement","handover","resume-handover","complete-retirement","rejoin","emergency-handover","cancel-retirement","retire-mobile","lan-config-transfer","revoke-transfer","pre-merge-backup","restore-backup","channel","auto","prepare-change","disconnect","rebuild","rotate","reveal"]),
    data: z.strictObject({
      endpoint: z.string().max(1024), region: z.string().max(128), bucket: z.string().max(256),
      prefix: z.string().max(1024), access_key: z.string().max(1024), secret_key: z.string().max(1024),
      recovery_key: z.string().max(256), passphrase: z.string().max(1024), ticket: z.string().max(32768),
      peer_id: id, credentials: z.boolean(), decryption: z.boolean(), auto: z.boolean(),
      confirmed:z.boolean(),change_id:z.string().regex(/^[a-f0-9]{48}$/),delete_previous:z.boolean(),delete_confirmation:z.string().regex(/^[a-f0-9]{48}$/),
      write: z.boolean(), prefer_lan: z.boolean(),
      backup_id: z.string().regex(/^[a-f0-9]{32}$/),
    }).partial(),
  }),
  z.strictObject({ kind: z.literal('requestSync') }),
  z.strictObject({ kind: z.literal('syncRequestStatus') }),
  z.strictObject({ kind: z.literal('cancelSyncRequest') }),
]);
export type SettingsCommand = z.infer<typeof settingsCommand>;
export type ShellKey = Extract<SettingsCommand, { kind: 'setShell' }>['key'];
export type Results = {
  models: ModelSnapshot;
  save: ModelSnapshot;
  probe: Api['ProbeResult'];
  shell: ShellOptions;
  setShell: ShellOptions;
  monitor: MonitorPage;
  sessionTrace: {
    events: { step: number | null; type: string; json: string }[];
    truncated: boolean;
    imported: boolean;
  };
  storage: Api['StorageUsage'];
  device: Api['DeviceIdentityResponse'];
  setDeviceName: Api['DeviceIdentityResponse'];
  host: Api['SyncHostInfoResponse'];
  network: Api['SyncHostInfoResponse'];
  peers: Api['PairedPeerResponse'][];
  authorizeProviders: Api['TransferStatus'];
  transferStatus: Api['TransferStatus'] | null;
  revokeTransfer: Api['TransferStatus'];
  revoke: Api['PairedPeerResponse'];
  pair: Api['PairingImage'];
  probeSync: SyncProbeResult;
  s3: Api['S3Result'];
  personalTransfer: unknown;
  requestSync: SyncRequestStatus;
  syncRequestStatus: SyncRequestStatus | null;
  cancelSyncRequest: SyncRequestStatus | null;
  history: Api['SyncHistory'];
  capture: Api['CaptureState'];
  setCapture: Api['CaptureState'];
  classification: Api['ClassificationState'];
  classificationMonitor: Api['ClassificationPage'];
  classificationDetail: Api['ClassificationDetail'];
  setClassificationTrace: Api['ClassificationState'];
  revealClassificationTrace: void;
  setClassification: Api['ClassificationState'];
  runClassification: Api['ClassificationState'];
  retryClassification: Api['ClassificationState'];
};
export type SettingsRequest = <C extends SettingsCommand>(command: C) => Promise<Results[C['kind']]>;
