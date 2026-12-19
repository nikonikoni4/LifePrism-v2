import { mkdir, mkdtemp, rm, writeFile, link } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { it, expect, vi } from 'vitest';
import { settingsCommand } from '@bridge/settings';
import { sessionTrace } from '../../main/sessionTrace';

it('limits previews to the selected turn and its effective request header', async () => {
  const root = await mkdtemp(join(tmpdir(), 'lp-trace-'));
  const id = '14e96c11-ae3e-4ac0-9107-c11eaf3dd7a2';
  const cmd = { kind: 'sessionTrace', id, turn: 2, action: 'read' } as const;
  const reveal = vi.fn();
  const folder = join(root, 'session', 'chat');
  const file = join(folder, id + '.jsonl');
  try {
    expect(settingsCommand.safeParse({ ...cmd, id: '../../other' }).success).toBe(false);
    expect(settingsCommand.safeParse({ ...cmd, turn: 0 }).success).toBe(false);
    await mkdir(folder, { recursive: true });
    const rows = [
      { type: 'meta_data', session_id: id, extra: { imported_turns: 1 } },
      { type: 'request/header', turn: 1, step: 1 },
      { type: 'assistant/message', turn: 1, data: 'previous' },
      { type: 'turn/start', turn: 2 },
      { type: 'text-chunk', turn: 2, step: 1, data: 'selected' },
      { type: 'turn/end', turn: 2 },
      { type: 'assistant/message', turn: 3, data: 'subsequent' },
    ];
    await writeFile(file, rows.map((row) => JSON.stringify(row)).join('\r\n'));
    const result = await sessionTrace(root, cmd, reveal);
    expect(result.events.map((e) => e.type)).toEqual([
      'turn/start',
      'request/header · 沿用',
      'text-chunk',
      'turn/end',
    ]);
    expect(JSON.stringify(result)).not.toMatch(/previous|subsequent/);
    expect(result.imported).toBe(false);
    expect(reveal).not.toHaveBeenCalled();
    await sessionTrace(root, { ...cmd, action: 'reveal' }, reveal);
    expect(reveal).toHaveBeenCalledWith(file);
    await writeFile(
      file,
      [rows[0], { type: 'assistant/message', turn: 2, data: 'x'.repeat(600000) }]
        .map((row) => JSON.stringify(row))
        .join('\n'),
    );
    expect((await sessionTrace(root, cmd, reveal)).truncated).toBe(true);
    await link(file, join(root, 'other'));
    await expect(sessionTrace(root, cmd, reveal)).rejects.toThrow('无法读取');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
