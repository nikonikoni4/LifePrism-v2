import type { HelpTopic } from './catalog';

export function helpPrompt(preview = false) {
  const prefix = preview ? 'lifeprism.help.preview.' : 'lifeprism.help.';
  function read(key: string) {
    try {
      return localStorage.getItem(prefix + key);
    } catch {
      return undefined;
    }
  }
  function write(key: string, value: string) {
    try {
      localStorage.setItem(prefix + key, value);
      return true;
    } catch {
      return false;
    }
  }
  return {
    muted: () => read('muted') === '1',
    setMuted: (value: boolean) => write('muted', value ? '1' : '0'),
    claim(topics: readonly HelpTopic[]) {
      if (!topics.length || (read('muted') ?? '0') === '1') return false;
      const edition = Math.max(...topics.map(t => t.edition));
      const seen = Number(read('seen'));
      return edition > seen && write('seen', String(edition));
    },
  };
}
