import { createReadStream } from 'node:fs';
import { stat } from 'node:fs/promises';
import { Readable } from 'node:stream';
import { transferStatus } from '@bridge/settings';
import {
  chatPage,
  chatSettings,
  chatTurn,
  streamEvent,
  type ChatCommand,
  type ChatPage,
  type ChatProgress,
  type ChatSettings,
  type Turn,
} from '@bridge/chat';
import {
  backendHealthResponseSchema,
  diaryConflictCopyResponseSchema,
  diaryDeleteResponseSchema,
  diaryEntryResponseSchema,
  diarySaveResponseSchema,
  mediaAttachmentResponseSchema,
  moodDeleteResponseSchema,
  moodEntryResponseSchema,
  moodFactorResponseSchema,
  moodWordResponseSchema,
  occConflictResponseSchema,
} from '@bridge/schemas';
import type {
  BackendHealthDto,
  RecordLoadOptions,
  RecordsData,
  RecordChange,
  CommitmentDto,
  CommitmentListDto,
  CommitmentStatus,
  CoreValueDto,
  CreateCommitmentInputDto,
  CreateCoreValueInputDto,
  CreateFilamentInputDto,
  CreateScenarioInputDto,
  DiaryConflictCopyDto,
  DiaryDeleteOutcomeDto,
  DiaryDeleteRequestDto,
  DiaryDeleteResponseDto,
  DiaryEntryDto,
  DiarySaveHttpRequest,
  DiarySaveOutcomeDto,
  DiarySaveRequestDto,
  DiarySaveResponseDto,
  DiarySnapshotDto,
  MediaAttachmentDto,
  MediaDeleteResponseDto,
  MediaKind,
  MirrorReconcileHttpRequest,
  MirrorReconcileResultDto,
  MoodCreateEntryInputDto,
  MoodCreateFactorInputDto,
  MoodCreateWordInputDto,
  MoodDeleteResponseDto,
  MoodEntryCreateHttpRequest,
  MoodEntryDto,
  MoodEntryUpdateHttpRequest,
  MoodFactorCreateHttpRequest,
  MoodFactorDto,
  MoodFactorUpdateHttpRequest,
  MoodLexiconReorderHttpRequest,
  MoodListEntriesParamsDto,
  MoodUpdateEntryInputDto,
  MoodUpdateFactorInputDto,
  MoodUpdateWordInputDto,
  MoodWordCreateHttpRequest,
  MoodWordDto,
  MoodWordUpdateHttpRequest,
  OccConflictDto,
  ResourceState,
  UpdateCommitmentInputDto,
  UpdateCoreValueInputDto,
  UpdateScenarioInputDto,
  ValueFilamentDto,
  ValueScenarioDto,
  ValueUniverseDto,
} from '@bridge/types';
import { z } from 'zod';
import type { ActiveBackendConnection, BackendProcessManager } from './backendProcess';

export class LocalApiError extends Error {
  readonly code: string;
  readonly status: number;

  constructor(code: string, message: string, status = 500) {
    super(message);
    this.name = 'LocalApiError';
    this.code = code;
    this.status = status;
  }
}

function assertSafeSyncSeq(value: unknown, field: string): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0) {
    throw new LocalApiError(
      'UNSAFE_SYNC_SEQ',
      `后端返回的 ${field} 超出安全整数范围，拒绝继续参与版本比较`,
      500,
    );
  }
  return value;
}

function parseOrThrow<T>(schema: z.ZodType<T>, raw: unknown, label: string): T {
  const parsed = schema.safeParse(raw);
  if (!parsed.success) {
    throw new LocalApiError(
      'INVALID_BACKEND_RESPONSE',
      `本地后端返回的 ${label} 结构校验失败`,
      502,
    );
  }
  return parsed.data;
}

const mirrorReconcileResponseSchema = z.object({
  actions: z.record(z.string(), z.string()),
  errors: z.record(z.string(), z.string()),
});

const mediaDeleteResponseSchema = z.object({
  id: z.string().min(1),
  deleted: z.boolean(),
});

export class LocalApiClient {
  private readonly backend: BackendProcessManager;

  constructor(backend: BackendProcessManager) {
    this.backend = backend;
  }

  private requireConnection(
    expectedConnectionGen?: number,
    expectedInstanceId?: string,
  ): ActiveBackendConnection {
    const conn = this.backend.getActiveConnection();
    if (!conn) {
      throw new LocalApiError('BACKEND_UNAVAILABLE', '本地后端尚未就绪，请稍后重试', 503);
    }
    if (expectedConnectionGen !== undefined && conn.connectionGen !== expectedConnectionGen) {
      throw new LocalApiError(
        'STALE_CONNECTION_GEN',
        '本地服务连接已更新，当前请求来自旧连接代次，已拒绝发送',
        409,
      );
    }
    if (expectedInstanceId !== undefined && conn.instanceId !== expectedInstanceId) {
      throw new LocalApiError(
        'INSTANCE_MISMATCH',
        '当前后端数据库实例已切换，已拒绝旧实例上下文的请求',
        409,
      );
    }
    return conn;
  }

  private verifyStillSameConnection(conn: ActiveBackendConnection): void {
    const current = this.backend.getActiveConnection();
    if (
      !current ||
      current.connectionGen !== conn.connectionGen ||
      current.instanceId !== conn.instanceId
    ) {
      throw new LocalApiError(
        'STALE_CONNECTION_GEN',
        '请求执行期间本地服务连接已切换，结果已隔离丢弃',
        409,
      );
    }
  }

  private async requestJson<T>(
    conn: ActiveBackendConnection,
    method: string,
    path: string,
    body?: unknown,
    timeoutMs = 15_000,
  ): Promise<{ status: number; data: T }> {
    const headers: Record<string, string> = {
      'X-LifePrism-Token': conn.localApiToken,
    };
    let encodedBody: string | undefined;
    if (body !== undefined) {
      headers['Content-Type'] = 'application/json';
      encodedBody = JSON.stringify(body);
    }

    let resp: Response;
    try {
      resp = await fetch(`${conn.localUrl}${path}`, {
        method,
        headers,
        body: encodedBody,
        redirect: 'error',
        signal: AbortSignal.timeout(timeoutMs),
      });
    } catch {
      throw new LocalApiError('TRANSPORT_ERROR', '无法连接到本地后端服务，操作结果待核实', 503);
    }

    const text = await resp.text();
    let parsed: unknown = null;
    if (text) {
      try {
        parsed = JSON.parse(text);
      } catch {
        parsed = { code: `HTTP_${resp.status}`, detail: '本地服务返回了非 JSON 响应' };
      }
    }
    return { status: resp.status, data: parsed as T };
  }

  async chat(
    cmd: Exclude<ChatCommand, { kind: 'openAgentDir' }>,
    emit: (event: ChatProgress) => void,
  ): Promise<ChatPage | ChatSettings | Turn> {
    const conn = this.requireConnection(cmd.generation, cmd.instance_id);
    const path = '/api/v1/chat/';
    const failure = (data: unknown) => {
      const parsed = z.object({ detail: z.string() }).safeParse(data);
      return new LocalApiError('CHAT_ERROR', parsed.success ? parsed.data.detail : '聊天服务暂时不可用');
    };
    if (cmd.kind !== 'send') {
      const res = cmd.kind === 'history'
        ? await this.requestJson(conn, 'GET', path + 'history?session_id=' + encodeURIComponent(cmd.session_id ?? 'default') + (cmd.before ? '&before=' + cmd.before : ''))
        : cmd.kind === 'settings'
          ? await this.requestJson(conn, 'GET', path + 'settings')
          : cmd.kind === 'saveSettings'
            ? await this.requestJson(conn, 'PUT', path + 'settings', {
                instance_id: cmd.instance_id,
                bot_name: cmd.bot_name,
                agents_md: cmd.agents_md,
                access: cmd.access,
              })
            : cmd.kind === 'decision'
              ? await this.requestJson(conn, 'POST', path + 'decision', {
                  instance_id: cmd.instance_id, session_id: cmd.session_id, run_id: cmd.run_id, action_id: cmd.action_id, approve: cmd.approve,
                })
              : await this.requestJson(conn, 'POST', path + 'stop', { instance_id: cmd.instance_id, session_id: cmd.session_id, run_id: cmd.run_id });
      this.verifyStillSameConnection(conn);
      if (res.status !== 200) throw failure(res.data);
      if (cmd.kind === 'stop' || cmd.kind === 'decision') return chatTurn.parse(res.data);
      if (cmd.kind === 'settings' || cmd.kind === 'saveSettings') {
        const parsed = chatSettings.parse(res.data);
        if (parsed.instance_id !== conn.instanceId) throw failure(null);
        return parsed;
      }
      const page = chatPage.parse(res.data);
      if (page.instance_id !== conn.instanceId) throw failure(null);
      return page;
    }
    const { run_id, instance_id, question, reference, retry_of, revision } = cmd;
    const res = await fetch(conn.localUrl + path + 'send', {
      method: 'POST', redirect: 'error', signal: AbortSignal.timeout(260_000),
      headers: { 'X-LifePrism-Token': conn.localApiToken, 'Content-Type': 'application/json' },
      body: JSON.stringify({ run_id, instance_id, question, reference, retry_of, revision, images: cmd.images, session_id: cmd.session_id }),
    });
    this.verifyStillSameConnection(conn);
    if (!res.ok || !res.body) throw failure(await res.json());
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    try {
      for (;;) {
        const { value, done } = await reader.read();
        this.verifyStillSameConnection(conn);
        if (done) throw new LocalApiError('CHAT_TRUNCATED', '连接中断，正在核对消息状态');
        buffer += decoder.decode(value, { stream: true });
        let end: number;
        while ((end = buffer.indexOf('\n\n')) >= 0) {
          const data = buffer.slice(0, end);
          buffer = buffer.slice(end + 2);
          if (!data.startsWith('data: ')) continue;
          const event = streamEvent.parse(JSON.parse(data.slice(6)));
          if ('result' in event) {
            if (event.result.run_id !== run_id) throw failure(null);
            return event.result;
          }
          if ('started' in event && event.started.run_id !== run_id) throw failure(null);
          emit(event);
        }
      }
    } finally {
      await reader.cancel().catch(() => undefined);
    }
  }

  async activity(cmd: import('@bridge/activity').ActivityCommand): Promise<unknown> {
    const conn = this.requireConnection();
    const routes = {
      categories: ['GET', 'categories'],
      saveCategory: ['PUT', 'categories'],
      removeCategory: ['POST', 'categories/delete'],
      logs: ['POST', 'logs'],
      labels: ['PUT', 'labels'],
      remove: ['POST', 'delete'],
      mappings: ['POST', 'mappings'],
      editMappings: ['PUT', 'mappings'],
      removeMappings: ['POST', 'mappings/delete'],
    } as const;
    const [method, path] = routes[cmd.kind];
    const result = await this.requestJson<unknown>(
      conn, method, '/api/v1/activity/' + path, 'data' in cmd ? cmd.data : undefined, 30000,
    );
    this.verifyStillSameConnection(conn);
    if (result.status < 200 || result.status >= 300) {
      const parsed = z.object({ detail: z.string() }).safeParse(result.data);
      throw new LocalApiError('ACTIVITY_ERROR', parsed.success ? parsed.data.detail : '活动请求失败', result.status);
    }
    return result.data;
  }

  async habits(cmd: import('@bridge/habits').HabitsCommand) {
    const conn = this.requireConnection();
    const result = cmd.kind === 'list'
      ? await this.requestJson<unknown>(conn, 'GET', '/api/v1/habits?zone=' + encodeURIComponent(cmd.zone), undefined, 15000)
      : await this.requestJson<unknown>(conn, 'POST', '/api/v1/habits', cmd.data, 15000);
    this.verifyStillSameConnection(conn);
    if (result.status !== 200) {
      const parsed = z.object({ detail: z.string() }).safeParse(result.data);
      throw new LocalApiError('HABITS_ERROR', parsed.success ? parsed.data.detail : '习惯请求失败', result.status);
    }
    return { data: result.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async timeBlocks(
    cmd: import('@bridge/timeBlocks').TimeBlocksCommand,
  ): Promise<{ data: unknown; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection();
    let method: 'GET' | 'POST' | 'PATCH' | 'DELETE';
    let path: string;
    let body: unknown;
    if (cmd.kind === 'list') {
      method = 'GET';
      const qs = new URLSearchParams({
        start: String(cmd.data.start),
        end: String(cmd.data.end),
      }).toString();
      path = `/api/v1/time-blocks?${qs}`;
    } else if (cmd.kind === 'create') {
      method = 'POST';
      path = '/api/v1/time-blocks';
      body = cmd.data;
    } else if (cmd.kind === 'update') {
      method = 'PATCH';
      const { id, ...rest } = cmd.data;
      path = `/api/v1/time-blocks/${encodeURIComponent(id)}`;
      body = rest;
    } else {
      method = 'DELETE';
      const params = new URLSearchParams();
      if (cmd.data.expected_state !== undefined) params.set('expected_state', cmd.data.expected_state);
      if (cmd.data.expected_sync_seq !== undefined) {
        params.set('expected_sync_seq', String(cmd.data.expected_sync_seq));
      }
      if (cmd.data.expected_instance_id !== undefined) {
        params.set('expected_instance_id', cmd.data.expected_instance_id);
      }
      const qs = params.toString();
      path = `/api/v1/time-blocks/${encodeURIComponent(cmd.data.id)}${qs ? `?${qs}` : ''}`;
    }
    const result = await this.requestJson<unknown>(conn, method, path, body, 15000);
    this.verifyStillSameConnection(conn);
    if (result.status < 200 || result.status >= 300) {
      const parsed = z.object({ detail: z.string() }).safeParse(result.data);
      throw new LocalApiError(
        'TIME_BLOCKS_ERROR',
        parsed.success ? parsed.data.detail : '时段记录请求失败',
        result.status,
      );
    }
    return {
      data: cmd.kind === 'remove' ? null : result.data,
      connectionGen: conn.connectionGen,
      instanceId: conn.instanceId,
    };
  }

  private transferChanges = Promise.resolve();

  setTransferEnabled(enabled: boolean): Promise<void> {
    const change = this.transferChanges.then(async () => {
      const conn = this.requireConnection();
      const result = await this.requestJson(conn, 'POST', '/api/v1/personal-transfer', {
        op: enabled ? 'enable' : 'disable',
      });
      this.verifyStillSameConnection(conn);
      if (result.status !== 200) throw new Error('未能切换文件传输，请重试。');
    });
    this.transferChanges = change.catch(() => {});
    return change;
  }

  async settings(
    cmd: Exclude<
      import('@bridge/settings').SettingsCommand,
      { kind: 'shell' | 'setShell' | 'sessionTrace' | 'revealClassificationTrace' | 'probeSync' }
    >,
  ): Promise<unknown> {
    const conn = this.requireConnection();
    const routes = {
      models: ['GET', 'settings/models'],
      monitor: ['POST', 'settings/agent-monitor'],
      save: ['PUT', 'settings/models'],
      probe: ['POST', 'settings/models/probe'],
      capture: ['GET', 'settings/capture'],
      setCapture: ['PUT', 'settings/capture'],
      classification: ['GET', 'settings/classification'],
      classificationMonitor: ['POST', 'settings/classification/monitor'],
      classificationDetail: ['POST', 'settings/classification/detail'],
      setClassificationTrace: ['PUT', 'settings/classification/trace'],
      setClassification: ['PUT', 'settings/classification'],
      runClassification: ['POST', 'settings/classification/run'],
      retryClassification: ['POST', 'settings/classification/retry'],
      storage: ['GET', 'settings/storage'],
      device: ['GET', 'sync/device'],
      setDeviceName: ['PUT', 'sync/device'],
      host: ['GET', 'sync/host-info'],
      network: ['POST', 'sync/refresh-network'],
      peers: ['GET', 'sync/pairing/peers'],
      s3: ['POST', 'sync/s3'],
      personalTransfer: ['POST', 'personal-transfer'],
      requestSync: ['POST', 'sync/requests'],
      syncRequestStatus: ['GET', 'sync/requests/current'],
      cancelSyncRequest: ['POST', 'sync/requests/cancel'],
      history: ['GET', 'settings/history'],
      pair: ['POST', 'settings/pair'],
      revoke: ['DELETE', 'sync/pairing/peers'],
      authorizeProviders: ['POST', 'sync/provider-transfers'],
      transferStatus: ['GET', 'sync/provider-transfers'],
      revokeTransfer: ['POST', 'sync/provider-transfers/revoke'],
    } as const;
    const [method, path] = routes[cmd.kind];
    const suffix =
      cmd.kind === 's3' ? '/' + cmd.action : cmd.kind === 'revoke' || cmd.kind === 'transferStatus'
        ? '/' + encodeURIComponent(cmd.peer)
        : cmd.kind === 'pair'
          ? '?address=' + encodeURIComponent(cmd.address)
          : '';
    const timeout =
      cmd.kind === 's3' ? 600000 : cmd.kind === 'probe'
        ? 30000 + 1000 * cmd.data.provider.timeout * (1 + cmd.data.provider.retries)
        : 30000;
    const result = await this.requestJson<unknown>(
      conn,
      method,
      '/api/v1/' + path + suffix,
      'data' in cmd ? cmd.data : undefined,
      timeout,
    );
    this.verifyStillSameConnection(conn);
    if (result.status < 200 || result.status >= 300) {
      const parsed = z.object({ detail: z.string() }).safeParse(result.data);
      throw new LocalApiError(
        'SETTINGS_ERROR',
        parsed.success ? parsed.data.detail : '设置请求失败',
        result.status,
      );
    }
    if (cmd.kind === 'transferStatus' && result.data === null) return null;
    if (cmd.kind === 'authorizeProviders' || cmd.kind === 'transferStatus' || cmd.kind === 'revokeTransfer') {
      const parsed = transferStatus.safeParse(result.data);
      if (!parsed.success) throw new LocalApiError('SETTINGS_ERROR', '授权状态无效', result.status);
      return parsed.data;
    }
    return result.data;
  }

  async getHealth(): Promise<BackendHealthDto> {
    const conn = this.requireConnection();
    const res = await this.requestJson<unknown>(conn, 'GET', '/api/v1/health');
    if (res.status !== 200) {
      throw new LocalApiError('HEALTH_ERROR', '读取本地服务健康状态失败', res.status);
    }
    const parsed = parseOrThrow(backendHealthResponseSchema, res.data, 'HealthResponse');
    this.verifyStillSameConnection(conn);
    return parsed;
  }

  async listDiaries(params?: {
    startDate?: string;
    endDate?: string;
    keyword?: string;
  }): Promise<DiaryEntryDto[]> {
    const conn = this.requireConnection();
    const qs = new URLSearchParams();
    if (params?.startDate) qs.set('start_date', params.startDate);
    if (params?.endDate) qs.set('end_date', params.endDate);
    if (params?.keyword) qs.set('keyword', params.keyword);
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    const res = await this.requestJson<unknown>(conn, 'GET', `/api/v1/diaries${suffix}`);
    if (res.status !== 200) {
      throw new LocalApiError('DIARY_LIST_FAILED', '获取日记列表失败', res.status);
    }
    const entries = parseOrThrow(z.array(diaryEntryResponseSchema), res.data, 'DiaryEntry[]');
    this.verifyStillSameConnection(conn);
    for (const entry of entries) {
      if (entry.instance_id !== conn.instanceId) {
        throw new LocalApiError('INSTANCE_MISMATCH', '返回日记列表的实例标识与当前连接不匹配', 502);
      }
    }
    return entries;
  }

  async getDiarySnapshot(date: string): Promise<DiarySnapshotDto> {
    const conn = this.requireConnection();
    const res = await this.requestJson<unknown>(conn, 'GET', `/api/v1/diaries/${encodeURIComponent(date)}`);
    this.verifyStillSameConnection(conn);

    if (res.status === 200) {
      const entry = parseOrThrow(diaryEntryResponseSchema, res.data, 'DiaryResponse');
      if (entry.date !== date || entry.instance_id !== conn.instanceId) {
        throw new LocalApiError('INVALID_BACKEND_RESPONSE', '后端返回的日记快照标识与请求不一致', 502);
      }
      return {
        state: 'active',
        date: entry.date,
        instanceId: entry.instance_id,
        syncSeq: entry.sync_seq,
        entry,
      };
    }

    if (res.status === 404) {
      const errObj = res.data as {
        resource_state?: ResourceState;
        sync_seq?: number;
        instance_id?: string;
        deleted_at?: string | null;
      };
      if (
        (errObj?.resource_state === 'absent' || errObj?.resource_state === 'deleted') &&
        typeof errObj.instance_id === 'string' &&
        errObj.instance_id === conn.instanceId &&
        typeof errObj.sync_seq === 'number'
      ) {
        const seq = assertSafeSyncSeq(errObj.sync_seq, 'sync_seq');
        return {
          state: errObj.resource_state,
          date,
          instanceId: errObj.instance_id,
          syncSeq: seq,
          deletedAt: typeof errObj.deleted_at === 'string' ? errObj.deleted_at : null,
          entry: null,
        };
      }
      throw new LocalApiError('INVALID_NOT_FOUND_SNAPSHOT', '后端未返回合法的空日记版本基线', 502);
    }

    throw new LocalApiError('DIARY_GET_FAILED', '读取日记失败', res.status);
  }

  async saveDiary(input: DiarySaveRequestDto): Promise<DiarySaveOutcomeDto> {
    let conn: ActiveBackendConnection;
    try {
      conn = this.requireConnection(input.connectionGen);
    } catch (err) {
      const apiErr = err instanceof LocalApiError ? err : new LocalApiError('UNAVAILABLE', '本地服务不可用', 503);
      return { ok: false, kind: 'unavailable', code: apiErr.code, detail: apiErr.message };
    }

    if (conn.instanceId !== input.expectedInstanceId) {
      return {
        ok: false,
        kind: 'instance_mismatch',
        code: 'INSTANCE_MISMATCH',
        detail: '当前后端数据库实例已切换，已阻止旧草稿直接写入新库',
      };
    }

    const payload: DiarySaveHttpRequest = {
      content_md: input.contentMd,
      expected_state: input.expectedState,
      expected_sync_seq: input.expectedSyncSeq,
      expected_instance_id: input.expectedInstanceId,
    };

    try {
      const res = await this.requestJson<unknown>(
        conn,
        'PUT',
        `/api/v1/diaries/${encodeURIComponent(input.date)}`,
        payload,
      );

      if (res.status === 200) {
        const saved: DiarySaveResponseDto = parseOrThrow(
          diarySaveResponseSchema,
          res.data,
          'DiarySaveResponse',
        );
        if (saved.instance_id !== input.expectedInstanceId || saved.date !== input.date) {
          return {
            ok: false,
            kind: 'instance_mismatch',
            code: 'INSTANCE_MISMATCH',
            detail: '后端返回的保存回执与请求实例或日期不一致',
          };
        }
        return { ok: true, entry: saved };
      }

      if (res.status === 409) {
        const body = res.data as { code?: string; detail?: string; conflict?: unknown };
        if (body?.conflict) {
          const conflict: OccConflictDto = parseOrThrow(
            occConflictResponseSchema,
            body.conflict,
            'OccConflict',
          );
          if (conflict.instance_id !== input.expectedInstanceId) {
            return {
              ok: false,
              kind: 'instance_mismatch',
              code: body.code ?? 'INSTANCE_MISMATCH',
              detail: body.detail ?? '数据库实例已变更',
            };
          }
          return {
            ok: false,
            kind: 'conflict',
            code: body.code ?? 'STALE_VERSION',
            detail: body.detail ?? '日记版本已更新，请对照后再保存',
            conflict,
          };
        }
      }

      const errBody = (res.data ?? {}) as { code?: string; detail?: string };
      return {
        ok: false,
        kind: res.status === 400 || res.status === 422 ? 'validation' : 'unknown',
        code: errBody.code ?? `HTTP_${res.status}`,
        detail: typeof errBody.detail === 'string' ? errBody.detail : '保存日记失败',
      };
    } catch (err) {
      const apiErr = err instanceof LocalApiError ? err : new LocalApiError('UNKNOWN', '保存日记时连接异常，结果待核实', 500);
      return { ok: false, kind: 'unknown', code: apiErr.code, detail: apiErr.message };
    }
  }

  async deleteDiary(input: DiaryDeleteRequestDto): Promise<DiaryDeleteOutcomeDto> {
    let conn: ActiveBackendConnection;
    try {
      conn = this.requireConnection(input.connectionGen);
    } catch (err) {
      const apiErr = err instanceof LocalApiError ? err : new LocalApiError('UNAVAILABLE', '本地服务不可用', 503);
      return { ok: false, kind: 'unavailable', code: apiErr.code, detail: apiErr.message };
    }

    if (conn.instanceId !== input.expectedInstanceId) {
      return {
        ok: false,
        kind: 'instance_mismatch',
        code: 'INSTANCE_MISMATCH',
        detail: '当前后端数据库实例已切换，已阻止删除请求',
      };
    }

    const qs = new URLSearchParams({
      expected_state: input.expectedState,
      expected_sync_seq: String(input.expectedSyncSeq),
      expected_instance_id: input.expectedInstanceId,
    });

    try {
      const res = await this.requestJson<unknown>(
        conn,
        'DELETE',
        `/api/v1/diaries/${encodeURIComponent(input.date)}?${qs.toString()}`,
      );

      if (res.status === 200) {
        const result: DiaryDeleteResponseDto = parseOrThrow(
          diaryDeleteResponseSchema,
          res.data,
          'DiaryDeleteResponse',
        );
        if (result.instance_id !== input.expectedInstanceId || result.date !== input.date) {
          return {
            ok: false,
            kind: 'instance_mismatch',
            code: 'INSTANCE_MISMATCH',
            detail: '删除回执的实例或日期与请求不一致',
          };
        }
        return { ok: true, result };
      }

      if (res.status === 409) {
        const body = res.data as { code?: string; detail?: string; conflict?: unknown };
        if (body?.conflict) {
          const conflict: OccConflictDto = parseOrThrow(
            occConflictResponseSchema,
            body.conflict,
            'OccConflict',
          );
          if (conflict.instance_id !== input.expectedInstanceId) {
            return {
              ok: false,
              kind: 'instance_mismatch',
              code: body.code ?? 'INSTANCE_MISMATCH',
              detail: body.detail ?? '数据库实例已变更',
            };
          }
          return {
            ok: false,
            kind: 'conflict',
            code: body.code ?? 'STALE_VERSION',
            detail: body.detail ?? '日记版本已变更，无法按旧基线删除',
            conflict,
          };
        }
      }

      const errBody = (res.data ?? {}) as { code?: string; detail?: string };
      return {
        ok: false,
        kind: res.status === 400 || res.status === 422 ? 'validation' : 'unknown',
        code: errBody.code ?? `HTTP_${res.status}`,
        detail: typeof errBody.detail === 'string' ? errBody.detail : '删除日记失败',
      };
    } catch (err) {
      const apiErr = err instanceof LocalApiError ? err : new LocalApiError('UNKNOWN', '删除日记时连接异常，结果待核实', 500);
      return { ok: false, kind: 'unknown', code: apiErr.code, detail: apiErr.message };
    }
  }

  async listConflicts(params?: {
    diaryDate?: string;
    unresolvedOnly?: boolean;
  }): Promise<DiaryConflictCopyDto[]> {
    const conn = this.requireConnection();
    const qs = new URLSearchParams();
    if (params?.diaryDate) qs.set('diary_date', params.diaryDate);
    if (params?.unresolvedOnly !== undefined) {
      qs.set('unresolved_only', String(params.unresolvedOnly));
    }
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    const res = await this.requestJson<unknown>(conn, 'GET', `/api/v1/diaries/conflicts${suffix}`);
    if (res.status !== 200) {
      throw new LocalApiError('CONFLICT_LIST_FAILED', '获取冲突副本列表失败', res.status);
    }
    const copies = parseOrThrow(
      z.array(diaryConflictCopyResponseSchema),
      res.data,
      'DiaryConflictCopy[]',
    );
    this.verifyStillSameConnection(conn);
    return copies;
  }

  async resolveConflict(
    conflictId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ copy: DiaryConflictCopyDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'POST',
      `/api/v1/diaries/conflicts/${encodeURIComponent(conflictId)}/resolve`,
    );
    if (res.status !== 200) {
      throw new LocalApiError('CONFLICT_RESOLVE_FAILED', '标记冲突副本已解决失败', res.status);
    }
    const copy = parseOrThrow(diaryConflictCopyResponseSchema, res.data, 'DiaryConflictResponse');
    return { copy, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async reconcileMirror(params?: {
    date?: string;
    force?: boolean;
    connectionGen?: number;
    expectedInstanceId?: string;
  }): Promise<{ result: MirrorReconcileResultDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(params?.connectionGen, params?.expectedInstanceId);
    const body: MirrorReconcileHttpRequest = { force: Boolean(params?.force) };
    if (params?.date) {
      body.date = params.date;
    }
    const res = await this.requestJson<unknown>(
      conn,
      'POST',
      '/api/v1/diaries/mirror/reconcile',
      body,
    );
    if (res.status !== 200) {
      throw new LocalApiError('MIRROR_RECONCILE_FAILED', '触发 Markdown 镜像协调失败', res.status);
    }
    const parsed = parseOrThrow(
      mirrorReconcileResponseSchema,
      res.data,
      'MirrorReconcileResponse',
    ) as MirrorReconcileResultDto;
    return { result: parsed, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async listMedia(params: {
    ownerType: string;
    ownerId?: string;
    ownerIds?: string[];
    includeDeleted?: boolean;
  }): Promise<MediaAttachmentDto[]> {
    if (params.ownerIds?.length === 0) return [];
    const conn = this.requireConnection();
    const qs = new URLSearchParams({
      owner_type: params.ownerType,
      include_deleted: String(Boolean(params.includeDeleted)),
    });
    if (params.ownerId) {
      qs.set('owner_id', params.ownerId);
    }
    for (const ownerId of params.ownerIds ?? []) {
      qs.append('owner_ids', ownerId);
    }
    const res = await this.requestJson<unknown>(conn, 'GET', `/api/v1/media?${qs.toString()}`);
    if (res.status !== 200) {
      throw new LocalApiError('MEDIA_LIST_FAILED', '读取媒体附件列表失败', res.status);
    }
    const items = parseOrThrow(
      z.array(mediaAttachmentResponseSchema),
      res.data,
      'MediaAttachment[]',
    );
    this.verifyStillSameConnection(conn);
    return items;
  }

  private async sendMediaUploadRequest(params: {
    conn: ActiveBackendConnection;
    body: ReadableStream<Uint8Array> | Buffer;
    contentLength: number;
    ownerType: string;
    ownerId: string;
    mediaKind: MediaKind;
    ext: string;
    mimeType: string;
    sortOrder: number;
    attachmentId?: string;
    staged?: boolean;
    onTransportError?: () => void;
  }): Promise<{ item: MediaAttachmentDto; connectionGen: number; instanceId: string }> {
    const qs = new URLSearchParams({
      owner_type: params.ownerType,
      owner_id: params.ownerId,
      media_kind: params.mediaKind,
      ext: params.ext,
      mime_type: params.mimeType,
      sort_order: String(params.sortOrder),
    });
    if (params.staged) qs.set('staged', 'true');
    if (params.attachmentId) {
      qs.set('attachment_id', params.attachmentId);
    }

    const requestInit: RequestInit & { duplex?: 'half' } = {
      method: 'POST',
      headers: {
        'X-LifePrism-Token': params.conn.localApiToken,
        'Content-Type': 'application/octet-stream',
        'Content-Length': String(params.contentLength),
      },
      body: params.body,
      redirect: 'error',
      signal: AbortSignal.timeout(120_000),
    };
    if (!(params.body instanceof Buffer)) {
      // Required by Node/Undici fetch for streaming request bodies.
      requestInit.duplex = 'half';
    }

    let resp: Response;
    try {
      resp = await fetch(`${params.conn.localUrl}/api/v1/media?${qs.toString()}`, requestInit);
    } catch {
      params.onTransportError?.();
      throw new LocalApiError(
        'MEDIA_UPLOAD_TRANSPORT_ERROR',
        '媒体上传中断或超时，请稍后核对附件列表',
        503,
      );
    }

    if (resp.status !== 201) {
      let detail = `上传失败 (HTTP ${resp.status})`;
      try {
        const errJson = (await resp.json()) as { detail?: string };
        if (typeof errJson.detail === 'string' && errJson.detail.length <= 160) {
          detail = errJson.detail;
        }
      } catch {
        // Ignore non-JSON error
      }
      throw new LocalApiError('MEDIA_UPLOAD_FAILED', detail, resp.status);
    }
    const raw = await resp.json();
    const item = parseOrThrow(mediaAttachmentResponseSchema, raw, 'MediaAttachmentResponse');
    return { item, connectionGen: params.conn.connectionGen, instanceId: params.conn.instanceId };
  }

  async streamUploadMediaFile(params: {
    filePath: string;
    ownerType: string;
    ownerId: string;
    mediaKind: MediaKind;
    ext: string;
    mimeType: string;
    sortOrder: number;
    connectionGen: number;
    expectedInstanceId?: string;
    attachmentId?: string;
    staged?: boolean;
  }): Promise<{ item: MediaAttachmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(params.connectionGen, params.expectedInstanceId);
    const fileStat = await stat(params.filePath);
    const nodeStream = createReadStream(params.filePath);
    const webStream = Readable.toWeb(nodeStream) as ReadableStream<Uint8Array>;
    return this.sendMediaUploadRequest({
      conn,
      body: webStream,
      contentLength: fileStat.size,
      ownerType: params.ownerType,
      ownerId: params.ownerId,
      mediaKind: params.mediaKind,
      ext: params.ext,
      mimeType: params.mimeType,
      sortOrder: params.sortOrder,
      attachmentId: params.attachmentId,
      staged: params.staged,
      onTransportError: () => {
        nodeStream.destroy();
      },
    });
  }

  async uploadMediaBuffer(params: {
    bytes: Uint8Array;
    ownerType: string;
    ownerId: string;
    mediaKind: MediaKind;
    ext: string;
    mimeType: string;
    sortOrder: number;
    connectionGen: number;
    expectedInstanceId?: string;
    attachmentId?: string;
    staged?: boolean;
  }): Promise<{ item: MediaAttachmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(params.connectionGen, params.expectedInstanceId);
    const body = Buffer.from(params.bytes.buffer, params.bytes.byteOffset, params.bytes.byteLength);
    return this.sendMediaUploadRequest({
      conn,
      body,
      contentLength: body.byteLength,
      ownerType: params.ownerType,
      ownerId: params.ownerId,
      mediaKind: params.mediaKind,
      ext: params.ext,
      mimeType: params.mimeType,
      sortOrder: params.sortOrder,
      attachmentId: params.attachmentId,
      staged: params.staged,
    });
  }

  async deleteMedia(
    attachmentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
    stagedOnly = false,
  ): Promise<{ result: MediaDeleteResponseDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/media/${encodeURIComponent(attachmentId)}${stagedOnly ? '?staged_only=true' : ''}`,
    );
    if (res.status !== 200) {
      throw new LocalApiError('MEDIA_DELETE_FAILED', '删除附件失败', res.status);
    }
    const result = parseOrThrow(mediaDeleteResponseSchema, res.data, 'MediaDeleteResponse');
    return { result, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateMediaSortOrder(
    attachmentId: string,
    sortOrder: number,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ item: MediaAttachmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'PATCH',
      `/api/v1/media/${encodeURIComponent(attachmentId)}/sort-order`,
      { sort_order: sortOrder },
    );
    if (res.status !== 200) {
      throw new LocalApiError('MEDIA_SORT_FAILED', '更新附件排序失败', res.status);
    }
    const item = parseOrThrow(mediaAttachmentResponseSchema, res.data, 'MediaAttachmentResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateMediaTranscript(
    attachmentId: string,
    transcriptText: string | null,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ item: MediaAttachmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'PATCH',
      `/api/v1/media/${encodeURIComponent(attachmentId)}/transcript`,
      { transcript_text: transcriptText },
    );
    if (res.status !== 200) {
      throw new LocalApiError('MEDIA_TRANSCRIPT_FAILED', '更新转写文本失败', res.status);
    }
    const item = parseOrThrow(mediaAttachmentResponseSchema, res.data, 'MediaAttachmentResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  // ==================== Mood API ====================

  private extractErrorDetail(raw: unknown, fallback: string): string {
    if (raw && typeof raw === 'object' && 'detail' in raw) {
      const detail = (raw as { detail?: unknown }).detail;
      if (typeof detail === 'string' && detail.trim().length > 0 && detail.length <= 200) {
        return detail;
      }
    }
    return fallback;
  }

  async listMoodEntries(params?: MoodListEntriesParamsDto): Promise<MoodEntryDto[]> {
    const conn = this.requireConnection();
    const qs = new URLSearchParams();
    if (params?.startTime) qs.set('start_time', params.startTime);
    if (params?.endTime) qs.set('end_time', params.endTime);
    if (params?.keyword) qs.set('keyword', params.keyword);
    if (params?.moodWord) qs.set('mood_word', params.moodWord);
    if (params?.factor) qs.set('factor', params.factor);
    const suffix = qs.toString() ? `?${qs.toString()}` : '';
    const res = await this.requestJson<unknown>(conn, 'GET', `/api/v1/mood/entries${suffix}`);
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_ENTRY_LIST_FAILED',
        this.extractErrorDetail(res.data, '获取心情记录失败'),
        res.status,
      );
    }
    const items = parseOrThrow(z.array(moodEntryResponseSchema), res.data, 'MoodEntry[]');
    this.verifyStillSameConnection(conn);
    return items;
  }

  async createMoodEntry(
    input: MoodCreateEntryInputDto,
  ): Promise<{ item: MoodEntryDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodEntryCreateHttpRequest = {
      score: input.score,
      mood_words: input.moodWords ?? [],
      factors: input.factors ?? [],
      content: input.content ?? '',
    };
    if (input.id) payload.id = input.id;
    if (input.occurredAt) payload.occurred_at = input.occurredAt;

    const res = await this.requestJson<unknown>(conn, 'POST', '/api/v1/mood/entries', payload);
    if (res.status !== 201) {
      throw new LocalApiError(
        'MOOD_ENTRY_CREATE_FAILED',
        this.extractErrorDetail(res.data, '保存心情记录失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodEntryResponseSchema, res.data, 'MoodEntryResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateMoodEntry(
    input: MoodUpdateEntryInputDto,
  ): Promise<{ item: MoodEntryDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodEntryUpdateHttpRequest = {};
    if (input.score !== undefined) payload.score = input.score;
    if (input.moodWords !== undefined) payload.mood_words = input.moodWords;
    if (input.factors !== undefined) payload.factors = input.factors;
    if (input.content !== undefined) payload.content = input.content;
    if (input.occurredAt !== undefined) payload.occurred_at = input.occurredAt;

    const res = await this.requestJson<unknown>(
      conn,
      'PATCH',
      `/api/v1/mood/entries/${encodeURIComponent(input.entryId)}`,
      payload,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_ENTRY_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新心情记录失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodEntryResponseSchema, res.data, 'MoodEntryResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteMoodEntry(
    entryId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ result: MoodDeleteResponseDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/mood/entries/${encodeURIComponent(entryId)}`,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_ENTRY_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除心情记录失败'),
        res.status,
      );
    }
    const result = parseOrThrow(moodDeleteResponseSchema, res.data, 'MoodDeleteResponse');
    return { result, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async listMoodWords(): Promise<MoodWordDto[]> {
    const conn = this.requireConnection();
    const res = await this.requestJson<unknown>(conn, 'GET', '/api/v1/mood/words');
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_WORD_LIST_FAILED',
        this.extractErrorDetail(res.data, '获取心情词库失败'),
        res.status,
      );
    }
    const items = parseOrThrow(z.array(moodWordResponseSchema), res.data, 'MoodWord[]');
    this.verifyStillSameConnection(conn);
    return items;
  }

  async createMoodWord(
    input: MoodCreateWordInputDto,
  ): Promise<{ item: MoodWordDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodWordCreateHttpRequest = {
      name: input.name,
      icon: input.icon ?? 'Sparkles',
      color: input.color ?? '#94a3b8',
      suggested_score: input.suggestedScore ?? 50,
    };
    if (input.sortOrder !== undefined) payload.sort_order = input.sortOrder;

    const res = await this.requestJson<unknown>(conn, 'POST', '/api/v1/mood/words', payload);
    if (res.status !== 201) {
      throw new LocalApiError(
        'MOOD_WORD_CREATE_FAILED',
        this.extractErrorDetail(res.data, '新增心情词失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodWordResponseSchema, res.data, 'MoodWordResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateMoodWord(
    input: MoodUpdateWordInputDto,
  ): Promise<{ item: MoodWordDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodWordUpdateHttpRequest = {};
    if (input.name !== undefined) payload.name = input.name;
    if (input.icon !== undefined) payload.icon = input.icon;
    if (input.color !== undefined) payload.color = input.color;
    if (input.suggestedScore !== undefined) payload.suggested_score = input.suggestedScore;
    if (input.sortOrder !== undefined) payload.sort_order = input.sortOrder;

    const res = await this.requestJson<unknown>(
      conn,
      'PATCH',
      `/api/v1/mood/words/${encodeURIComponent(input.wordId)}`,
      payload,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_WORD_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新心情词失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodWordResponseSchema, res.data, 'MoodWordResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async reorderMoodWords(
    orderedIds: string[],
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ items: MoodWordDto[]; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const payload: MoodLexiconReorderHttpRequest = { ordered_ids: orderedIds };
    const res = await this.requestJson<unknown>(conn, 'PUT', '/api/v1/mood/words/order', payload);
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_WORD_REORDER_FAILED',
        this.extractErrorDetail(res.data, '调整心情词顺序失败'),
        res.status,
      );
    }
    const items = parseOrThrow(z.array(moodWordResponseSchema), res.data, 'MoodWord[]');
    return { items, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteMoodWord(
    wordId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ result: MoodDeleteResponseDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/mood/words/${encodeURIComponent(wordId)}`,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_WORD_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除心情词失败'),
        res.status,
      );
    }
    const result = parseOrThrow(moodDeleteResponseSchema, res.data, 'MoodDeleteResponse');
    return { result, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async listMoodFactors(): Promise<MoodFactorDto[]> {
    const conn = this.requireConnection();
    const res = await this.requestJson<unknown>(conn, 'GET', '/api/v1/mood/factors');
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_FACTOR_LIST_FAILED',
        this.extractErrorDetail(res.data, '获取影响因素词库失败'),
        res.status,
      );
    }
    const items = parseOrThrow(z.array(moodFactorResponseSchema), res.data, 'MoodFactor[]');
    this.verifyStillSameConnection(conn);
    return items;
  }

  async createMoodFactor(
    input: MoodCreateFactorInputDto,
  ): Promise<{ item: MoodFactorDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodFactorCreateHttpRequest = { name: input.name };
    if (input.sortOrder !== undefined) payload.sort_order = input.sortOrder;

    const res = await this.requestJson<unknown>(conn, 'POST', '/api/v1/mood/factors', payload);
    if (res.status !== 201) {
      throw new LocalApiError(
        'MOOD_FACTOR_CREATE_FAILED',
        this.extractErrorDetail(res.data, '新增影响因素失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodFactorResponseSchema, res.data, 'MoodFactorResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateMoodFactor(
    input: MoodUpdateFactorInputDto,
  ): Promise<{ item: MoodFactorDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const payload: MoodFactorUpdateHttpRequest = {};
    if (input.name !== undefined) payload.name = input.name;
    if (input.sortOrder !== undefined) payload.sort_order = input.sortOrder;

    const res = await this.requestJson<unknown>(
      conn,
      'PATCH',
      `/api/v1/mood/factors/${encodeURIComponent(input.factorId)}`,
      payload,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_FACTOR_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新影响因素失败'),
        res.status,
      );
    }
    const item = parseOrThrow(moodFactorResponseSchema, res.data, 'MoodFactorResponse');
    return { item, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async reorderMoodFactors(
    orderedIds: string[],
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ items: MoodFactorDto[]; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const payload: MoodLexiconReorderHttpRequest = { ordered_ids: orderedIds };
    const res = await this.requestJson<unknown>(conn, 'PUT', '/api/v1/mood/factors/order', payload);
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_FACTOR_REORDER_FAILED',
        this.extractErrorDetail(res.data, '调整影响因素顺序失败'),
        res.status,
      );
    }
    const items = parseOrThrow(z.array(moodFactorResponseSchema), res.data, 'MoodFactor[]');
    return { items, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteMoodFactor(
    factorId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ result: MoodDeleteResponseDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/mood/factors/${encodeURIComponent(factorId)}`,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'MOOD_FACTOR_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除影响因素失败'),
        res.status,
      );
    }
    const result = parseOrThrow(moodDeleteResponseSchema, res.data, 'MoodDeleteResponse');
    return { result, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  // ==================== Values ====================

  async getValuesUniverse(): Promise<ValueUniverseDto> {
    const conn = this.requireConnection();
    const res = await this.requestJson<ValueUniverseDto>(conn, 'GET', '/api/v1/values/universe');
    if (res.status !== 200) {
      throw new LocalApiError(
        'VALUES_LOAD_FAILED',
        this.extractErrorDetail(res.data, '加载价值场失败'),
        res.status,
      );
    }
    return res.data;
  }

  async createCoreValue(
    input: CreateCoreValueInputDto,
  ): Promise<{ item: CoreValueDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<CoreValueDto>(conn, 'POST', '/api/v1/values', body);
    if (res.status !== 201) {
      throw new LocalApiError(
        'VALUE_CREATE_FAILED',
        this.extractErrorDetail(res.data, '创建核心价值失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateCoreValue(
    input: UpdateCoreValueInputDto,
  ): Promise<{ item: CoreValueDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { valueId, connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<CoreValueDto>(
      conn,
      'PATCH',
      `/api/v1/values/${encodeURIComponent(valueId)}`,
      body,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'VALUE_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新核心价值失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteCoreValue(
    valueId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/values/${encodeURIComponent(valueId)}`,
    );
    if (res.status !== 204) {
      throw new LocalApiError(
        'VALUE_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除核心价值失败'),
        res.status,
      );
    }
    return { connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async createValueScenario(
    input: CreateScenarioInputDto,
  ): Promise<{ item: ValueScenarioDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { valueId, connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<ValueScenarioDto>(
      conn,
      'POST',
      `/api/v1/values/${encodeURIComponent(valueId)}/scenarios`,
      body,
    );
    if (res.status !== 201) {
      throw new LocalApiError(
        'SCENARIO_CREATE_FAILED',
        this.extractErrorDetail(res.data, '创建践行条目失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateValueScenario(
    input: UpdateScenarioInputDto,
  ): Promise<{ item: ValueScenarioDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { scenarioId, connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<ValueScenarioDto>(
      conn,
      'PATCH',
      `/api/v1/values/scenarios/${encodeURIComponent(scenarioId)}`,
      body,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'SCENARIO_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新践行条目失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteValueScenario(
    scenarioId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/values/scenarios/${encodeURIComponent(scenarioId)}`,
    );
    if (res.status !== 204) {
      throw new LocalApiError(
        'SCENARIO_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除践行条目失败'),
        res.status,
      );
    }
    return { connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async createValueFilament(
    input: CreateFilamentInputDto,
  ): Promise<{ item: ValueFilamentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<ValueFilamentDto>(
      conn,
      'POST',
      '/api/v1/values/filaments',
      body,
    );
    if (res.status !== 201) {
      throw new LocalApiError(
        'FILAMENT_CREATE_FAILED',
        this.extractErrorDetail(res.data, '创建价值连线失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteValueFilament(
    filamentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/values/filaments/${encodeURIComponent(filamentId)}`,
    );
    if (res.status !== 204) {
      throw new LocalApiError(
        'FILAMENT_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除价值连线失败'),
        res.status,
      );
    }
    return { connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async loadRecords(options: RecordLoadOptions = {}): Promise<RecordsData> {
    const conn = this.requireConnection();
    const base = '/api/v1/custom-records';
    const types = await this.requestJson<RecordsData['types']>(conn, 'GET', base + '/types');
    if (types.status !== 200) throw new LocalApiError('RECORDS_LOAD', '加载记录类型失败', types.status);
    const data: RecordsData = { types: types.data, entries: [] };
    if (options.entryId) {
      const detail = await this.requestJson<RecordsData['entries'][number]>(
        conn, 'GET', base + '/entries/' + encodeURIComponent(options.entryId),
      );
      if (detail.status === 200) data.entries.push(detail.data);
      else if (detail.status !== 404) {
        throw new LocalApiError('RECORDS_LOAD', '加载记录详情失败', detail.status);
      }
    } else {
      Object.assign(data, await this.loadRecordWindow(conn, base, options));
    }
    const activeIds = new Set(data.types.map((type) => type.id));
    if (data.entries.some((entry) => !activeIds.has(entry.type_id))) {
      const deleted = await this.requestJson<RecordsData['types']>(conn, 'GET', base + '/types?deleted_only=true');
      if (deleted.status !== 200) throw new LocalApiError('RECORDS_LOAD', '加载历史类型失败', deleted.status);
      data.deletedTypes = deleted.data;
    }
    this.verifyStillSameConnection(conn);
    return data;
  }

  private async loadRecordWindow(conn: ActiveBackendConnection, base: string, options: RecordLoadOptions) {
    const entries: RecordsData['entries'] = [];
    const limit = 100;
    const query = new URLSearchParams({ limit: String(limit) });
    if (options.startTime) query.set('start_time', options.startTime);
    if (options.endTime) query.set('end_time', options.endTime);
    for (;;) {
      const page = await this.requestJson<RecordsData['entries']>(
        conn, 'GET', base + '/entries?' + query.toString() + '&offset=' + entries.length,
      );
      if (page.status !== 200) throw new LocalApiError('RECORDS_LOAD', '加载记录失败', page.status);
      entries.push(...page.data);
      if (page.data.length < limit) break;
    }
    let hasEarlier = false;
    if (options.startTime) {
      const before = new Date(options.startTime).getTime() - 1;
      if (Number.isFinite(before)) {
        const probe = new URLSearchParams({
          limit: '1',
          offset: '0',
          // The API uses an inclusive microsecond upper bound.
          end_time: new Date(before).toISOString().replace(/Z$/, '999Z'),
        });
        const page = await this.requestJson<RecordsData['entries']>(
          conn, 'GET', base + '/entries?' + probe.toString(),
        );
        if (page.status !== 200) throw new LocalApiError('RECORDS_LOAD', '加载记录范围失败', page.status);
        hasEarlier = page.data.length > 0;
      }
    }
    return { entries, hasEarlier };
  }

  async changeRecord(input: RecordChange): Promise<void> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const baseline = {
      expected_state: input.syncSeq ? 'active' : 'absent',
      expected_sync_seq: input.syncSeq,
      expected_instance_id: input.expectedInstanceId,
    };
    const collection = input.action === 'delete' ? input.collection : input.action === 'type' ? 'types' : 'entries';
    const path = '/api/v1/custom-records/' + collection + '/' + encodeURIComponent(input.id);
    const response = input.action === 'delete'
      ? await this.requestJson(conn, 'DELETE', path + '?' + new URLSearchParams({
          ...baseline, expected_sync_seq: String(input.syncSeq),
        }))
      : await this.requestJson(conn, 'PUT', path, {
          ...baseline,
          data: input.data,
          ...(input.action === 'entry' ? { remove: input.remove, media_order: input.media_order, transcripts: input.transcripts } : {}),
        });
    this.verifyStillSameConnection(conn);
    if (response.status !== 200) {
      throw new LocalApiError('RECORDS_CHANGE', response.status === 409
        ? '记录已变更，请保留当前内容并重新打开最新版本。'
        : this.extractErrorDetail(response.data, '记录保存失败'), response.status);
    }
  }

  // ==================== Commitments ====================

  async listCommitments(status?: CommitmentStatus): Promise<CommitmentListDto> {
    const conn = this.requireConnection();
    const qs = status ? `?status=${encodeURIComponent(status)}` : '';
    const res = await this.requestJson<CommitmentListDto>(conn, 'GET', `/api/v1/commitments${qs}`);
    if (res.status !== 200) {
      throw new LocalApiError(
        'COMMITMENTS_LIST_FAILED',
        this.extractErrorDetail(res.data, '加载承诺列表失败'),
        res.status,
      );
    }
    return res.data;
  }

  async createCommitment(
    input: CreateCommitmentInputDto,
  ): Promise<{ item: CommitmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<CommitmentDto>(conn, 'POST', '/api/v1/commitments', body);
    if (res.status !== 201) {
      throw new LocalApiError(
        'COMMITMENT_CREATE_FAILED',
        this.extractErrorDetail(res.data, '创建承诺失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async updateCommitment(
    input: UpdateCommitmentInputDto,
  ): Promise<{ item: CommitmentDto; connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(input.connectionGen, input.expectedInstanceId);
    const { commitmentId, connectionGen: _cg, expectedInstanceId: _ei, ...body } = input;
    const res = await this.requestJson<CommitmentDto>(
      conn,
      'PATCH',
      `/api/v1/commitments/${encodeURIComponent(commitmentId)}`,
      body,
    );
    if (res.status !== 200) {
      throw new LocalApiError(
        'COMMITMENT_UPDATE_FAILED',
        this.extractErrorDetail(res.data, '更新承诺失败'),
        res.status,
      );
    }
    return { item: res.data, connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }

  async deleteCommitment(
    commitmentId: string,
    connectionGen: number,
    expectedInstanceId?: string,
  ): Promise<{ connectionGen: number; instanceId: string }> {
    const conn = this.requireConnection(connectionGen, expectedInstanceId);
    const res = await this.requestJson<unknown>(
      conn,
      'DELETE',
      `/api/v1/commitments/${encodeURIComponent(commitmentId)}`,
    );
    if (res.status !== 204) {
      throw new LocalApiError(
        'COMMITMENT_DELETE_FAILED',
        this.extractErrorDetail(res.data, '删除承诺失败'),
        res.status,
      );
    }
    return { connectionGen: conn.connectionGen, instanceId: conn.instanceId };
  }
}
