// @vitest-environment node
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mockCipherState = vi.hoisted(() => ({
  available: true,
  decryptShouldThrow: false,
}));

vi.mock('electron', () => ({
  safeStorage: {
    isEncryptionAvailable: () => mockCipherState.available,
    encryptString: (text: string) => Buffer.from(`ENC:${text}`, 'utf-8'),
    decryptString: (buf: Buffer) => {
      if (mockCipherState.decryptShouldThrow) {
        throw new Error('DPAPI decrypt failed');
      }
      const s = buf.toString('utf-8');
      if (!s.startsWith('ENC:')) {
        throw new Error('Not encrypted payload');
      }
      return s.slice(4);
    },
  },
}));

import { EmergencyDraftStore } from '../../main/draftStore';

describe('EmergencyDraftStore concurrency & strict encryption (P0-05, P1-01, P0-02)', () => {
  let tempDir: string;

  beforeEach(async () => {
    mockCipherState.available = true;
    mockCipherState.decryptShouldThrow = false;
    tempDir = await mkdtemp(join(tmpdir(), 'lifeprism-draft-test-'));
  });

  afterEach(async () => {
    await rm(tempDir, { recursive: true, force: true });
  });

  it('P1-01 / DS-11: refuses plaintext fallback when safeStorage encryption is unavailable', async () => {
    mockCipherState.available = false;
    const store = new EmergencyDraftStore(tempDir);

    const ack = await store.saveDiaryDraft({
      instanceId: 'win#a1b2c3d4e5f6',
      date: '2026-12-15',
      sessionId: 'sess-1',
      revision: 1,
      contentMd: '高度私密日记正文',
      baseState: 'active',
      baseSyncSeq: 1,
    });

    expect(ack.saved).toBe(false);
    expect(ack.protectedByOs).toBe(false);

    const intentAck = await store.saveConflictIntent({
      instanceId: 'win#a1b2c3d4e5f6',
      date: '2026-12-15',
      conflictId: 'copy-1',
      conflictContentHash: 'h1',
      action: 'append',
      baseState: 'active',
      baseSyncSeq: 1,
      targetContentMd: '合并私密正文',
      targetContentHash: 'h2',
      stage: 'planned',
      confirmedSyncSeq: null,
    });
    expect(intentAck.saved).toBe(false);
    expect(intentAck.reason).toBe('encryption_unavailable');
  });

  it('P0-05 / DS-05 & DS-06: serializes concurrent saves and conditional clears without losing newer revision', async () => {
    const store = new EmergencyDraftStore(tempDir);
    const instanceId = 'win#a1b2c3d4e5f6';
    const date = '2026-12-15';

    // Seed rev 1
    const ack1 = await store.saveDiaryDraft({
      instanceId,
      date,
      sessionId: 'sess-1',
      revision: 1,
      contentMd: 'rev1',
      baseState: 'active',
      baseSyncSeq: 1,
    });
    expect(ack1.saved).toBe(true);

    // Fire concurrent rev 4, stale rev 3, and stale clear(maxRevision=1) together many times
    for (let round = 0; round < 5; round += 1) {
      const base = round * 10 + 2;
      await Promise.all([
        store.clearDiaryDraft(instanceId, date, base - 1),
        store.saveDiaryDraft({
          instanceId,
          date,
          sessionId: 'sess-1',
          revision: base + 2,
          contentMd: `rev-${base + 2}`,
          baseState: 'active',
          baseSyncSeq: 1,
        }),
        store.saveDiaryDraft({
          instanceId,
          date,
          sessionId: 'sess-1',
          revision: base + 1,
          contentMd: `rev-${base + 1}`,
          baseState: 'active',
          baseSyncSeq: 1,
        }),
      ]);

      const loaded = await store.loadDiaryDraft(instanceId, date);
      expect(loaded).not.toBeNull();
      expect(loaded?.revision).toBe(base + 2);
      expect(loaded?.contentMd).toBe(`rev-${base + 2}`);
    }
  });

  it('P0-02: stores conflict intents per conflictId so multiple copies on same date never overwrite each other', async () => {
    const store = new EmergencyDraftStore(tempDir);
    const instanceId = 'win#a1b2c3d4e5f6';
    const date = '2026-12-15';

    await store.saveConflictIntent({
      instanceId,
      date,
      conflictId: 'copy-A',
      conflictContentHash: 'ha',
      action: 'append',
      baseState: 'active',
      baseSyncSeq: 1,
      targetContentMd: 'target-A',
      targetContentHash: 'ta',
      stage: 'planned',
      confirmedSyncSeq: null,
    });
    await store.saveConflictIntent({
      instanceId,
      date,
      conflictId: 'copy-B',
      conflictContentHash: 'hb',
      action: 'overwrite',
      baseState: 'active',
      baseSyncSeq: 1,
      targetContentMd: 'target-B',
      targetContentHash: 'tb',
      stage: 'main_confirmed',
      confirmedSyncSeq: 2,
    });

    // Verify both distinct files exist and load independently by conflictId
    const loadedA = await store.loadConflictIntent(instanceId, date, 'copy-A');
    const loadedB = await store.loadConflictIntent(instanceId, date, 'copy-B');
    const allIntents = await store.listConflictIntents(instanceId, date);
    expect(loadedA?.targetContentMd).toBe('target-A');
    expect(loadedB?.targetContentMd).toBe('target-B');
    expect(allIntents).toHaveLength(2);

    const files = await import('node:fs/promises').then((m) => m.readdir(tempDir));
    const intentFiles = files.filter((f) => f.startsWith('conflict-intent-'));
    expect(intentFiles.length).toBe(2);
  });

  it('P1-01 / DS-12: corrupted draft file is preserved and not silently overwritten by subsequent save', async () => {
    const store = new EmergencyDraftStore(tempDir);
    const instanceId = 'win#a1b2c3d4e5f6';
    const date = '2026-12-15';

    // Create a valid draft, then corrupt it on disk
    await store.saveDiaryDraft({
      instanceId,
      date,
      sessionId: 'sess-1',
      revision: 1,
      contentMd: '原始重要草稿',
      baseState: 'active',
      baseSyncSeq: 1,
    });
    const files = await import('node:fs/promises').then((m) => m.readdir(tempDir));
    const draftFile = files.find((f) => f.startsWith('diary-draft-'))!;
    const fullPath = join(tempDir, draftFile);
    await writeFile(fullPath, '{"version":1,"protectedByOs":true,"payloadBase64":"CORRUPTED"}', 'utf-8');

    mockCipherState.decryptShouldThrow = true;
    const ack = await store.saveDiaryDraft({
      instanceId,
      date,
      sessionId: 'sess-2',
      revision: 1,
      contentMd: '覆盖尝试',
      baseState: 'active',
      baseSyncSeq: 1,
    });

    // Must refuse silent overwrite and preserve raw corrupted file!
    expect(ack.saved).toBe(false);
    const rawAfter = await readFile(fullPath, 'utf-8');
    expect(rawAfter).toContain('CORRUPTED');

    // loadDiaryDraftResult must report decryption_failed instead of masquerading as not_found!
    const loadRes = await store.loadDiaryDraftResult(instanceId, date);
    expect(loadRes.status).toBe('decryption_failed');
  });

  it('P0-05 / DS-07: old session clearDiaryDraft MUST NOT delete a newer session draft', async () => {
    const store = new EmergencyDraftStore(tempDir);
    const instanceId = 'win#a1b2c3d4e5f6';
    const date = '2026-12-15';

    const saveNew = await store.saveDiaryDraft({
      instanceId,
      date,
      sessionId: 'sess-new',
      revision: 1,
      contentMd: '新会话重要内容',
      baseState: 'active',
      baseSyncSeq: 2,
    });
    expect(saveNew.saved).toBe(true);

    // Stale old session attempts conditional clear with higher maxRevision -> MUST BE REJECTED!
    const cleared = await store.clearDiaryDraft({
      instanceId,
      date,
      sessionId: 'sess-old',
      maxRevision: 99,
    });
    expect(cleared).toBe(false);

    const loaded = await store.loadDiaryDraft(instanceId, date);
    expect(loaded?.sessionId).toBe('sess-new');
    expect(loaded?.contentMd).toBe('新会话重要内容');
  });
});
