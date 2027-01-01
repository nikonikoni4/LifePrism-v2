// @vitest-environment node
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import type { BackendStatusDto } from '@bridge/types';
import {
  recordChangeSchema,
  diaryDeleteRequestSchema,
  diaryDraftSaveSchema,
  diarySaveRequestSchema,
} from '@bridge/schemas';
import { BackendProcessManager } from '../../main/backendProcess';
import { LocalApiClient } from '../../main/localApiClient';
import { uploadMediaByteItems, uploadMediaFilePaths } from '../../main/mediaUpload';
import { assertNotRealUserDataPath } from '../../main/pathPolicy';

const REPO_ROOT = resolve(__dirname, '..', '..', '..');

// Minimal valid 1x1 PNG header + bytes for real media upload/streaming verification
const SAMPLE_PNG_BYTES = Buffer.from(
  '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000a49444154789c63000100000500010d0a2db40000000049454e44ae426082',
  'hex',
);

describe('Real Electron-main <-> Python-FastAPI end-to-end integration', () => {
  it('spawns real backend in isolated tmp dir, runs diary OCC + mirror + media stream + lock contention, and stops cleanly', async () => {
    const tempRoot = await mkdtemp(join(tmpdir(), 'lifeprism-desktop-e2e-'));
    assertNotRealUserDataPath(tempRoot, 'e2e tempRoot');
    const dataDir = join(tempRoot, 'data');
    const statuses: BackendStatusDto[] = [];

    const manager = new BackendProcessManager({
      repoRoot: REPO_ROOT,
      dataDir,
      enableSyncHost: false,
      enableDiaryMirror: true,
      onStatusChange: (s) => statuses.push(s),
    });

    try {
      // 1. Real backend startup, JSON stdout ready handshake, and /api/v1/health check
      const started = await manager.start();
      expect(started.state).toBe('ready');
      expect(started.instanceId).toBeTruthy();
      expect(started.mirrorEnabled).toBe(true);
      expect(started.connectionGen).toBe(1);

      const conn = manager.getActiveConnection();
      expect(conn).not.toBeNull();
      const api = new LocalApiClient(manager);

      const health = await api.getHealth();
      expect(health.status).toBe('ok');
      expect(health.instance_id).toBe(started.instanceId);
      expect(health.mirror_enabled).toBe(true);
      expect(await api.settings({ kind: 'models' })).toMatchObject({
        instance_id: started.instanceId,
        revision: 0,
        config: { providers: [] },
      });
      expect(await api.settings({ kind: 'host' })).toMatchObject({ enabled: false });
      expect(await api.settings({ kind: 'history' })).toEqual({ events: [] });
      expect(await api.settings({ kind: 'peers' })).toEqual([]);
      const listTransfers = () => api.settings({ kind: 'personalTransfer', data: { op: 'list' } });
      await expect(listTransfers()).rejects.toThrow('请先在电脑设置中启用文件传输');
      await api.setTransferEnabled(true);
      await expect(listTransfers()).rejects.toThrow('请先配对');
      await api.setTransferEnabled(false);
      await expect(listTransfers()).rejects.toThrow('请先在电脑设置中启用文件传输');
      const capture = { enabled: false, interval: 10, idle_seconds: 180 };
      const classification = {
        enabled: false,
        interval_minutes: 5,
        minimum_seconds: 10,
        long_seconds: 600,
        multipurpose: ['chrome', 'msedge', 'firefox'],
      };
      expect(await api.settings({ kind: 'classification' })).toMatchObject({
        config: classification,
      });
      expect(await api.activity({kind: 'categories'})).toHaveLength(8);
      expect(await api.activity({
        kind: 'logs',
        data: {start: 0, end: 86400000, search: '', order: 'oldest', category: null, sub: null, offset: 0, limit: 50},
      })).toEqual({ items: [], total: 0 });
      await expect(api.activity({kind: 'remove', data: {ids: ['unknown']}})).rejects.toThrow();
      const changed = { ...classification, minimum_seconds: 15 };
      await api.settings({ kind: 'setClassification', data: changed });
      expect(await api.settings({ kind: 'runClassification' })).toMatchObject({ config: changed });
      await expect(api.settings({ kind: 'retryClassification' })).rejects.toThrow();
      await api.settings({ kind: 'setCapture', data: capture });
      expect(await api.settings({ kind: 'capture' })).toMatchObject({
        config: capture,
        status: 'paused',
      });

      // 2. Second backend against SAME dataDir must immediately fail due to OS DataDirLock
      const rival = new BackendProcessManager({
        repoRoot: REPO_ROOT,
        dataDir,
        enableSyncHost: false,
        enableDiaryMirror: true,
        onStatusChange: () => {},
      });
      const rivalStatus = await rival.start();
      expect(rivalStatus.state).toBe('error');
      await rival.stop();

      // 3. Initial diary snapshot is absent with syncSeq=0
      const emptySnap = await api.getDiarySnapshot('2026-12-15');
      expect(emptySnap.state).toBe('absent');
      expect(emptySnap.syncSeq).toBe(0);
      expect(emptySnap.instanceId).toBe(started.instanceId);

      // 4. Save diary -> validate exact IPC Zod contract first, then save + verify .md mirror file
      const contentV1 = '# 端到端实测\n今天把桌面端与本地 Python 后端彻底打通了。';
      const savePayload = diarySaveRequestSchema.parse({
        date: '2026-12-15',
        contentMd: contentV1,
        expectedState: 'absent',
        expectedSyncSeq: 0,
        expectedInstanceId: started.instanceId!,
        connectionGen: started.connectionGen,
      });
      diaryDraftSaveSchema.parse({
        instanceId: started.instanceId!,
        date: '2026-12-15',
        sessionId: 'sess-e2e-1',
        revision: 1,
        contentMd: contentV1,
        baseState: 'absent',
        baseSyncSeq: 0,
      });
      const saveV1 = await api.saveDiary(savePayload);
      expect(saveV1.ok).toBe(true);
      if (!saveV1.ok) throw new Error('Expected saveV1 to succeed');
      expect(saveV1.entry.sync_seq).toBeGreaterThanOrEqual(1);
      expect(saveV1.entry.mirror_status).toBe('synced');

      const mirrorText = await readFile(
        join(dataDir, 'diary', '2026', '12', '2026-12-15.md'),
        'utf-8',
      );
      expect(mirrorText).toBe(contentV1);

      // 5. Real backend keyword search finds the saved diary
      const searchMatches = await api.listDiaries({ keyword: 'Python 后端' });
      expect(searchMatches).toHaveLength(1);
      expect(searchMatches[0]?.date).toBe('2026-12-15');

      // 6. Stale OCC baseline MUST return HTTP 409 conflict without silently overwriting
      const staleSave = await api.saveDiary({
        date: '2026-12-15',
        contentMd: '# 过期写入尝试',
        expectedState: 'absent',
        expectedSyncSeq: 0,
        expectedInstanceId: started.instanceId!,
        connectionGen: started.connectionGen,
      });
      expect(staleSave.ok).toBe(false);
      if (staleSave.ok) throw new Error('Expected stale save to conflict');
      expect(staleSave.kind).toBe('conflict');
      if (staleSave.kind === 'conflict') {
        expect(staleSave.conflict.current_sync_seq).toBe(saveV1.entry.sync_seq);
        expect(staleSave.conflict.latest?.content_md).toBe(contentV1);
      }

      // 7. Streaming media upload + list + authenticated Range streaming fetch
      const samplePngPath = join(tempRoot, 'sample.png');
      await writeFile(samplePngPath, SAMPLE_PNG_BYTES);
      const { item: uploaded } = await api.streamUploadMediaFile({
        filePath: samplePngPath,
        ownerType: 'diary',
        ownerId: '2026-12-15',
        mediaKind: 'image',
        ext: 'png',
        mimeType: 'image/png',
        sortOrder: 0,
        connectionGen: started.connectionGen,
      });
      expect(uploaded.owner_type).toBe('diary');
      expect(uploaded.owner_id).toBe('2026-12-15');
      expect(uploaded.size_bytes).toBe(SAMPLE_PNG_BYTES.length);

      const mediaList = await api.listMedia({ ownerType: 'diary', ownerId: '2026-12-15' });
      expect(mediaList.map((m) => m.id)).toContain(uploaded.id);

      const rangeResp = await fetch(`${conn!.localUrl}/api/v1/media/${uploaded.id}/content`, {
        headers: {
          'X-LifePrism-Token': conn!.localApiToken,
          Range: 'bytes=0-7',
        },
      });
      expect(rangeResp.status).toBe(206);
      const headerChunk = Buffer.from(await rangeResp.arrayBuffer());
      expect(headerChunk.equals(SAMPLE_PNG_BYTES.subarray(0, 8))).toBe(true);

      // 8. OCC-protected delete -> validate IPC Zod contract, then delete
      const deletePayload = diaryDeleteRequestSchema.parse({
        date: '2026-12-15',
        expectedState: 'active',
        expectedSyncSeq: saveV1.entry.sync_seq,
        expectedInstanceId: started.instanceId!,
        connectionGen: started.connectionGen,
      });
      const delRes = await api.deleteDiary(deletePayload);
      expect(delRes.ok).toBe(true);

      const deletedSnap = await api.getDiarySnapshot('2026-12-15');
      expect(deletedSnap.state).toBe('deleted');
      expect(deletedSnap.entry).toBeNull();

      // 9. Mood vertical slice: presets, entry + preallocated media, batch media fetch, cascade delete
      const words = await api.listMoodWords();
      const factors = await api.listMoodFactors();
      expect(words.length).toBeGreaterThanOrEqual(7);
      expect(factors.length).toBeGreaterThanOrEqual(18);

      const preMoodId = 'mood_e2e_001';
      await api.streamUploadMediaFile({
        filePath: samplePngPath,
        ownerType: 'mood_entry',
        ownerId: preMoodId,
        mediaKind: 'image',
        ext: 'png',
        mimeType: 'image/png',
        sortOrder: 0,
        connectionGen: started.connectionGen,
        expectedInstanceId: started.instanceId!,
      });

      const { item: createdMood } = await api.createMoodEntry({
        id: preMoodId,
        score: 84,
        moodWords: ['喜悦', '宁静'],
        factors: ['工作'],
        content: '端到端心情测试',
        connectionGen: started.connectionGen,
        expectedInstanceId: started.instanceId!,
      });
      expect(createdMood.id).toBe(preMoodId);
      expect(createdMood.score).toBe(84);

      const batchMoodMedia = await api.listMedia({ ownerType: 'mood_entry' });
      expect(batchMoodMedia.some((m) => m.owner_id === preMoodId)).toBe(true);

      const { result: deletedMood } = await api.deleteMoodEntry(
        preMoodId,
        started.connectionGen,
        started.instanceId!,
      );
      expect(deletedMood.deleted).toBe(true);

      const batchAfterDelete = await api.listMedia({ ownerType: 'mood_entry' });
      expect(batchAfterDelete.some((m) => m.owner_id === preMoodId)).toBe(false);

      // Exercise the generated records contract with the live isolated backend.
      const records = await api.loadRecords();
      expect(records.types[0]?.name).toBe('随手记');
      const guard = {
        connectionGen: started.connectionGen,
        expectedInstanceId: health.instance_id,
      };
      const owner = { ownerType: 'custom_record' as const, ownerId: 'record-e2e' };
      const chosen = await uploadMediaFilePaths(api, [samplePngPath], { ...guard, ...owner });
      const pasted = await uploadMediaByteItems(api, [
        { fileName: 'pasted.png', mimeType: 'image/png', bytes: SAMPLE_PNG_BYTES },
      ], { ...guard, ...owner });
      expect([...chosen.failures, ...pasted.failures]).toEqual([]);
      expect(await api.listMedia(owner)).toEqual([]);
      const kept = chosen.items[0]!.id;
      const discarded = pasted.items[0]!.id;
      expect(kept).not.toBe(discarded);
      const note = recordChangeSchema.parse({
        ...guard,
        id: 'record-e2e',
        action: 'entry',
        syncSeq: 0,
        data: {
          type_id: records.types[0]!.id,
          occurred_at: '2026-12-15T23:59:59.999999Z',
          content_md: '随手写下 **一句话**',
          fields: {},
          value_snapshot: '专注',
        },
        remove: [discarded],
        media_order: [kept],
        transcripts: {},
      });
      await api.changeRecord(note);
      expect((await api.listMedia(owner)).map((item) => item.id)).toEqual([kept]);
      // A lost save response can lead to a later discard. Published media must survive.
      const cleanup = await api.deleteMedia(kept, guard.connectionGen, guard.expectedInstanceId, true);
      expect(cleanup.result.deleted).toBe(false);
      expect((await api.listMedia(owner)).map((item) => item.id)).toEqual([kept]);
      await expect(api.changeRecord(note)).rejects.toThrow('记录已变更');
      const savedRecord = (await api.loadRecords()).entries[0]!;
      expect(savedRecord.value_snapshot).toBe('专注');
      expect((await api.loadRecords({ entryId: savedRecord.id })).entries).toEqual([savedRecord]);
      const nextDay = await api.loadRecords({ startTime: '2026-12-16T00:00:00.000Z' });
      expect(nextDay.entries).toEqual([]);
      expect(nextDay.hasEarlier).toBe(true);
      const inclusive = await api.loadRecords({ endTime: '2026-12-15T23:59:59.999999Z' });
      expect(inclusive.entries).toEqual([savedRecord]);
      await api.changeRecord({
        ...guard,
        id: savedRecord.id,
        action: 'delete',
        collection: 'entries',
        syncSeq: savedRecord.sync_seq,
      });
      expect((await api.loadRecords()).entries).toEqual([]);
      expect((await api.loadRecords({ entryId: savedRecord.id })).entries).toEqual([]);
    } finally {
      await manager.stop();
      expect(manager.getStatus().state).toBe('stopped');
      await rm(tempRoot, { recursive: true, force: true });
    }
  }, 30_000);
});
