import { createReadStream } from 'node:fs';
import { lstat } from 'node:fs/promises';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import type { Results, SettingsCommand } from '@bridge/settings';

type Trace = Results['sessionTrace'];
type Command = Extract<SettingsCommand, { kind: 'sessionTrace' }>;
const previewLimit = 512 * 1024;

export async function revealClassificationTrace(
  root: string,
  day: string,
  id: string,
  reveal: (file: string) => void,
) {
  const folder = join(root, 'diagnostics');
  const base = join(folder, 'classification');
  const dated = join(base, day);
  const file = join(dated, id + '.jsonl');
  try {
    for (const dir of [folder, base, dated]) {
      const stat = await lstat(dir);
      if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error();
    }
    const stat = await lstat(file);
    if (!stat.isFile() || stat.isSymbolicLink() || stat.nlink !== 1) throw new Error();
    reveal(file);
  } catch {
    throw new Error('分类轨迹文件不存在或已过期');
  }
}

export async function sessionTrace(
  root: string,
  cmd: Command,
  reveal: (path: string) => void,
): Promise<Trace> {
  // IPC has already validated the UUID. Never accept a renderer-supplied path.
  const folder = join(root, 'session');
  const chat = join(folder, 'chat');
  const file = join(chat, cmd.id + '.jsonl');
  try {
    for (const dir of [folder, chat]) {
      const stat = await lstat(dir);
      if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error();
    }
    const stat = await lstat(file);
    if (!stat.isFile() || stat.isSymbolicLink() || stat.nlink !== 1) throw new Error();
    if (cmd.action === 'reveal') {
      reveal(file);
      return { events: [], truncated: false, imported: false };
    }
    return await readTurn(file, cmd);
  } catch {
    throw new Error('无法读取会话文件，请检查文件是否存在且完整。');
  }
}

async function readTurn(file: string, { id, turn }: Command): Promise<Trace> {
  const input = createReadStream(file, { encoding: 'utf8' });
  const lines = createInterface({ input, crlfDelay: Infinity });
  const result: Trace = { events: [], truncated: false, imported: false };
  let meta = true;
  let inherited = '';
  let remaining = previewLimit;
  function add(type: string, step: number | null, raw: string) {
    if (remaining <= 0 || result.events.length >= 500) {
      result.truncated = true;
      return;
    }
    const json = raw.length > remaining ? raw : JSON.stringify(JSON.parse(raw), null, 2);
    result.events.push({ type, step, json: json.slice(0, remaining) });
    remaining -= json.length;
    if (remaining < 0) result.truncated = true;
  }
  try {
    for await (const line of lines) {
      const row = JSON.parse(line);
      if (meta) {
        if (row.type !== 'meta_data' || row.session_id !== id) throw new Error();
        result.imported = turn <= (row.extra?.imported_turns ?? 0);
        meta = false;
        continue;
      }
      if (row.turn < turn && row.type === 'request/header') inherited = line;
      if (row.turn !== turn) continue;
      if (row.type === 'request/header') inherited = '';
      if (inherited && ['assistant/message', 'text-chunk', 'step/end'].includes(row.type)) {
        add('request/header · 沿用', row.step ?? null, inherited);
        inherited = '';
      }
      add(row.type, row.step ?? null, line);
      if (row.type === 'turn/end' || result.truncated) break;
    }
    if (!result.events.length) throw new Error();
    return result;
  } finally {
    lines.close();
    input.destroy();
  }
}
