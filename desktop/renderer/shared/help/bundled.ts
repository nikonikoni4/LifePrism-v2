/// <reference types="vite/client" />
import { helpCatalog } from './catalog';

function load(manifests: Record<string, string>, media: Record<string, string>) {
  return helpCatalog(
    Object.values(manifests),
    new Map(Object.entries(media).map(([path, url]) => [path.slice(path.lastIndexOf('/') + 1), url])),
  );
}

export const helpPreview = import.meta.env.MODE === 'help-preview';
export const bundledHelp = load(
  import.meta.glob<string>('@help-content/*.json', { eager: true, query: '?raw', import: 'default' }),
  import.meta.glob<string>('@help-content/*.{png,jpg,jpeg,gif,mp4,m4v,mov}', {
    eager: true,
    query: '?url&no-inline',
    import: 'default',
  }),
);
