import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { homeCommand, homeLayout, type HomeLayout } from '@bridge/home';

export function handleHomeLayout(
  root: string,
  currentInstance: string | null,
  input: unknown,
): HomeLayout | null {
  const cmd = homeCommand.parse(input);
  if (currentInstance !== cmd.instanceId) throw new Error('本地数据实例已切换');
  const key = createHash('sha256').update(currentInstance).digest('hex');
  const prefix = !cmd.view || cmd.view === 'home' ? 'home' : 'report-' + cmd.view;
  const file = join(root, prefix + '-' + key + '.json');
  if (cmd.action === 'load') {
    if (!existsSync(file)) return null;
    return homeLayout.parse(JSON.parse(readFileSync(file, 'utf8')));
  }
  mkdirSync(root, { recursive: true });
  writeFileSync(file + '.tmp', JSON.stringify(cmd.layout), { mode: 0o600 });
  renameSync(file + '.tmp', file);
  return cmd.layout;
}
