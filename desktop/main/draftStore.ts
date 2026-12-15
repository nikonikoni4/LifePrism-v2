import { createHash, randomUUID } from 'node:crypto';
import { mkdir, readdir, readFile, rename, unlink, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { safeStorage } from 'electron';
import type {
  DiaryConflictIntentDto,
  DiaryConflictIntentSaveAckDto,
  DiaryDraftClearInputDto,
  DiaryDraftDto,
  DiaryDraftLoadResultDto,
  DiaryDraftSaveAckDto,
  DiaryDraftSaveInputDto,
} from '@bridge/types';

export interface DraftCipher {
  isEncryptionAvailable(): boolean;
  encryptString(plainText: string): Buffer;
  decryptString(encrypted: Buffer): string;
}

const DEFAULT_CIPHER: DraftCipher = {
  isEncryptionAvailable: () => safeStorage.isEncryptionAvailable(),
  encryptString: (plainText: string) => safeStorage.encryptString(plainText),
  decryptString: (encrypted: Buffer) => safeStorage.decryptString(encrypted),
};

interface Envelope {
  version: 1;
  protectedByOs: true;
  payloadBase64: string;
}

type DecodeResult<T> =
  | { status: 'ok'; data: T; protectedByOs: true }
  | { status: 'corrupted'; error: string }
  | { status: 'decryption_failed'; error: string };

type FileReadStatus<T> =
  | { status: 'ok'; data: T; protectedByOs: true }
  | { status: 'not_found' }
  | { status: 'corrupted'; error: string }
  | { status: 'decryption_failed'; error: string }
  | { status: 'io_error'; error: string };

function keyFileName(prefix: string, ...parts: string[]): string {
  const hash = createHash('sha256').update(parts.join('|')).digest('hex').slice(0, 24);
  return `${prefix}-${hash}.json`;
}

function encodeEncryptedEnvelope(
  plainJson: string,
  cipher: DraftCipher,
): { ok: true; envelope: Envelope } | { ok: false; reason: 'encryption_unavailable' | 'io_error'; error: string } {
  if (!cipher.isEncryptionAvailable()) {
    return {
      ok: false,
      reason: 'encryption_unavailable',
      error: '系统加密存储（safeStorage）当前不可用，拒绝以明文写入私密草稿',
    };
  }
  try {
    const encrypted = cipher.encryptString(plainJson);
    return {
      ok: true,
      envelope: {
        version: 1,
        protectedByOs: true,
        payloadBase64: encrypted.toString('base64'),
      },
    };
  } catch {
    return {
      ok: false,
      reason: 'io_error',
      error: '系统加密存储执行加密失败，已保留内存内容',
    };
  }
}

function decodeEncryptedEnvelope<T>(rawText: string, cipher: DraftCipher): DecodeResult<T> {
  let env: unknown;
  try {
    env = JSON.parse(rawText);
  } catch {
    return { status: 'corrupted', error: '本地草稿文件 JSON 结构损坏' };
  }
  if (!env || typeof env !== 'object') {
    return { status: 'corrupted', error: '本地草稿封装格式无效' };
  }
  const candidate = env as Partial<Envelope> & { protectedByOs?: unknown };
  if (candidate.version !== 1 || typeof candidate.payloadBase64 !== 'string') {
    return { status: 'corrupted', error: '本地草稿封装版本或载荷无效' };
  }
  if (candidate.protectedByOs !== true) {
    return { status: 'corrupted', error: '拒绝读取未受系统加密保护的明文草稿文件' };
  }
  if (!cipher.isEncryptionAvailable()) {
    return { status: 'decryption_failed', error: '系统加密存储当前不可用，无法解密本地草稿' };
  }
  let jsonText: string;
  try {
    const buf = Buffer.from(candidate.payloadBase64, 'base64');
    jsonText = cipher.decryptString(buf);
  } catch {
    return { status: 'decryption_failed', error: '本地草稿解密失败，原始加密文件已保留' };
  }
  try {
    return {
      status: 'ok',
      data: JSON.parse(jsonText) as T,
      protectedByOs: true,
    };
  } catch {
    return { status: 'corrupted', error: '解密后的草稿载荷结构损坏' };
  }
}

async function atomicWriteFile(filePath: string, content: string): Promise<void> {
  const tmpPath = `${filePath}.${process.pid}.${randomUUID()}.tmp`;
  try {
    await writeFile(tmpPath, content, { encoding: 'utf-8', mode: 0o600 });
    await rename(tmpPath, filePath);
  } catch (err) {
    await unlink(tmpPath).catch(() => {});
    throw err;
  }
}

function isErrnoNotFound(err: unknown): boolean {
  return Boolean(err && typeof err === 'object' && 'code' in err && (err as { code?: unknown }).code === 'ENOENT');
}

export class EmergencyDraftStore {
  private readonly dirPath: string;
  private readonly cipher: DraftCipher;
  private readonly resourceLocks = new Map<string, Promise<unknown>>();

  constructor(dirPath: string, cipher: DraftCipher = DEFAULT_CIPHER) {
    this.dirPath = dirPath;
    this.cipher = cipher;
  }

  private async ensureDir(): Promise<void> {
    await mkdir(this.dirPath, { recursive: true });
  }

  private withResourceLock<T>(lockKey: string, task: () => Promise<T>): Promise<T> {
    const prev = this.resourceLocks.get(lockKey) ?? Promise.resolve();
    const run = prev.catch(() => {}).then(task);
    const tail = run.then(
      () => undefined,
      () => undefined,
    );
    this.resourceLocks.set(lockKey, tail);
    void tail.finally(() => {
      if (this.resourceLocks.get(lockKey) === tail) {
        this.resourceLocks.delete(lockKey);
      }
    });
    return run;
  }

  private async readEncryptedFile<T>(
    filePath: string,
    validate: (data: T) => boolean,
  ): Promise<FileReadStatus<T>> {
    let raw: string;
    try {
      raw = await readFile(filePath, 'utf-8');
    } catch (err) {
      if (isErrnoNotFound(err)) {
        return { status: 'not_found' };
      }
      return { status: 'io_error', error: '读取本地应急草稿文件失败' };
    }
    const decoded = decodeEncryptedEnvelope<T>(raw, this.cipher);
    if (decoded.status !== 'ok') {
      return decoded;
    }
    if (!validate(decoded.data)) {
      return { status: 'corrupted', error: '草稿文件归属信息与目标日记不匹配' };
    }
    return decoded;
  }

  async saveDiaryDraft(input: DiaryDraftSaveInputDto): Promise<DiaryDraftSaveAckDto> {
    const lockKey = `diary:${input.instanceId}:${input.date}`;
    return this.withResourceLock(lockKey, async () => {
      try {
        await this.ensureDir();
        const target = join(this.dirPath, keyFileName('diary-draft', input.instanceId, input.date));
        const existing = await this.readEncryptedFile<Omit<DiaryDraftDto, 'protectedByOs'>>(
          target,
          (d) => d.instanceId === input.instanceId && d.date === input.date,
        );

        if (
          (existing.status === 'corrupted' ||
            existing.status === 'decryption_failed' ||
            existing.status === 'io_error') &&
          !input.forceOverwrite
        ) {
          return {
            saved: false,
            revision: input.revision,
            protectedByOs: false,
            reason: 'existing_unreadable',
            error: existing.error,
          };
        }

        if (existing.status === 'ok') {
          if (existing.data.sessionId === input.sessionId) {
            if (existing.data.revision > input.revision) {
              return {
                saved: true,
                revision: existing.data.revision,
                protectedByOs: true,
                error: null,
              };
            }
          } else if (
            !input.forceOverwrite &&
            input.supersedeSessionId !== existing.data.sessionId
          ) {
            return {
              saved: false,
              revision: input.revision,
              protectedByOs: false,
              reason: 'recovery_draft_protected',
              error: '存在尚未处理的上一会话恢复草稿，拒绝覆盖',
            };
          }
        }

        const record: Omit<DiaryDraftDto, 'protectedByOs'> = {
          instanceId: input.instanceId,
          date: input.date,
          sessionId: input.sessionId,
          revision: input.revision,
          contentMd: input.contentMd,
          baseState: input.baseState,
          baseSyncSeq: input.baseSyncSeq,
          updatedAt: new Date().toISOString(),
        };
        const encoded = encodeEncryptedEnvelope(JSON.stringify(record), this.cipher);
        if (!encoded.ok) {
          return {
            saved: false,
            revision: input.revision,
            protectedByOs: false,
            reason: encoded.reason,
            error: encoded.error,
          };
        }

        await atomicWriteFile(target, JSON.stringify(encoded.envelope));
        return {
          saved: true,
          revision: input.revision,
          protectedByOs: true,
          error: null,
        };
      } catch {
        return {
          saved: false,
          revision: input.revision,
          protectedByOs: false,
          reason: 'io_error',
          error: '应急草稿落盘失败',
        };
      }
    });
  }

  async loadDiaryDraftResult(instanceId: string, date: string): Promise<DiaryDraftLoadResultDto> {
    const lockKey = `diary:${instanceId}:${date}`;
    return this.withResourceLock(lockKey, async () => {
      const target = join(this.dirPath, keyFileName('diary-draft', instanceId, date));
      const res = await this.readEncryptedFile<Omit<DiaryDraftDto, 'protectedByOs'>>(
        target,
        (d) => d.instanceId === instanceId && d.date === date,
      );
      if (res.status === 'ok') {
        return {
          status: 'ok',
          draft: { ...res.data, protectedByOs: true },
          error: null,
        };
      }
      if (res.status === 'not_found') {
        return { status: 'not_found', draft: null, error: null };
      }
      return { status: res.status, draft: null, error: res.error };
    });
  }

  async loadDiaryDraft(instanceId: string, date: string): Promise<DiaryDraftDto | null> {
    const result = await this.loadDiaryDraftResult(instanceId, date);
    return result.status === 'ok' ? result.draft : null;
  }

  async clearDiaryDraft(
    instanceIdOrInput: string | DiaryDraftClearInputDto,
    dateArg?: string,
    maxRevisionArg?: number,
    sessionIdArg?: string,
  ): Promise<boolean> {
    const params: DiaryDraftClearInputDto =
      typeof instanceIdOrInput === 'string'
        ? {
            instanceId: instanceIdOrInput,
            date: dateArg ?? '',
            maxRevision: maxRevisionArg,
            sessionId: sessionIdArg,
          }
        : instanceIdOrInput;

    const lockKey = `diary:${params.instanceId}:${params.date}`;
    return this.withResourceLock(lockKey, async () => {
      const target = join(this.dirPath, keyFileName('diary-draft', params.instanceId, params.date));
      const existing = await this.readEncryptedFile<Omit<DiaryDraftDto, 'protectedByOs'>>(
        target,
        (d) => d.instanceId === params.instanceId && d.date === params.date,
      );
      if (existing.status === 'not_found') {
        return false;
      }
      if (existing.status !== 'ok') {
        if (!params.force) {
          // Never silently delete corrupted/undecryptable drafts.
          return false;
        }
      } else if (!params.force) {
        if (params.sessionId !== undefined && existing.data.sessionId !== params.sessionId) {
          return false;
        }
        if (params.maxRevision !== undefined && existing.data.revision > params.maxRevision) {
          return false;
        }
      }

      try {
        await unlink(target);
        return true;
      } catch {
        return false;
      }
    });
  }

  async listDiaryDrafts(instanceId: string): Promise<DiaryDraftDto[]> {
    try {
      const files = await readdir(this.dirPath);
      const results: DiaryDraftDto[] = [];
      for (const file of files) {
        if (!file.startsWith('diary-draft-') || !file.endsWith('.json')) continue;
        try {
          const raw = await readFile(join(this.dirPath, file), 'utf-8');
          const decoded = decodeEncryptedEnvelope<Omit<DiaryDraftDto, 'protectedByOs'>>(
            raw,
            this.cipher,
          );
          if (decoded.status === 'ok' && decoded.data.instanceId === instanceId) {
            results.push({ ...decoded.data, protectedByOs: true });
          }
        } catch {
          // Skip unreadable files without deleting them.
        }
      }
      return results.sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    } catch {
      return [];
    }
  }

  async saveConflictIntent(
    intent: Omit<DiaryConflictIntentDto, 'updatedAt'>,
  ): Promise<DiaryConflictIntentSaveAckDto> {
    const lockKey = `conflict-intent:${intent.instanceId}:${intent.date}:${intent.conflictId}`;
    return this.withResourceLock(lockKey, async () => {
      try {
        await this.ensureDir();
        const target = join(
          this.dirPath,
          keyFileName('conflict-intent', intent.instanceId, intent.date, intent.conflictId),
        );
        const record: DiaryConflictIntentDto = {
          ...intent,
          updatedAt: new Date().toISOString(),
        };
        const encoded = encodeEncryptedEnvelope(JSON.stringify(record), this.cipher);
        if (!encoded.ok) {
          return {
            saved: false,
            protectedByOs: false,
            reason: encoded.reason,
            error: encoded.error,
          };
        }
        await atomicWriteFile(target, JSON.stringify(encoded.envelope));
        return { saved: true, protectedByOs: true, error: null };
      } catch {
        return {
          saved: false,
          protectedByOs: false,
          reason: 'io_error',
          error: '冲突处理意图加密落盘失败',
        };
      }
    });
  }

  async loadConflictIntent(
    instanceId: string,
    date: string,
    conflictId: string,
  ): Promise<DiaryConflictIntentDto | null> {
    const lockKey = `conflict-intent:${instanceId}:${date}:${conflictId}`;
    return this.withResourceLock(lockKey, async () => {
      const target = join(
        this.dirPath,
        keyFileName('conflict-intent', instanceId, date, conflictId),
      );
      const res = await this.readEncryptedFile<DiaryConflictIntentDto>(
        target,
        (d) => d.instanceId === instanceId && d.date === date && d.conflictId === conflictId,
      );
      return res.status === 'ok' ? res.data : null;
    });
  }

  async listConflictIntents(instanceId: string, date: string): Promise<DiaryConflictIntentDto[]> {
    try {
      const files = await readdir(this.dirPath);
      const results: DiaryConflictIntentDto[] = [];
      for (const file of files) {
        if (!file.startsWith('conflict-intent-') || !file.endsWith('.json')) continue;
        try {
          const raw = await readFile(join(this.dirPath, file), 'utf-8');
          const decoded = decodeEncryptedEnvelope<DiaryConflictIntentDto>(raw, this.cipher);
          if (
            decoded.status === 'ok' &&
            decoded.data.instanceId === instanceId &&
            decoded.data.date === date
          ) {
            results.push(decoded.data);
          }
        } catch {
          // Preserve unreadable files.
        }
      }
      return results.sort((a, b) => b.updatedAt.localeCompare(a.updatedAt));
    } catch {
      return [];
    }
  }

  async clearConflictIntent(
    instanceId: string,
    date: string,
    conflictId: string,
  ): Promise<boolean> {
    const lockKey = `conflict-intent:${instanceId}:${date}:${conflictId}`;
    return this.withResourceLock(lockKey, async () => {
      const target = join(
        this.dirPath,
        keyFileName('conflict-intent', instanceId, date, conflictId),
      );
      try {
        await unlink(target);
        return true;
      } catch {
        return false;
      }
    });
  }
}
