import { z } from 'zod';

export type HelpSlot = 'intro' | `page:${string}` | `setting:${string}`;
const identifier = /^[a-z0-9][a-z0-9._-]*$/;
const slot = /^(intro|(page|setting):[a-z0-9][a-z0-9._-]*)$/;
const label = z.string().trim().min(1);
const schema = z.object({
  id: z.string().regex(identifier),
  slots: z.array(z.string().regex(slot)).min(1),
  title: label,
  category: label,
  text: z.string().trim().optional(),
  order: z.int().nonnegative().default(0),
  edition: z.int().positive().default(1),
  platforms: z.array(z.enum(['windows', 'ios'])).optional(),
  media: z.object({ file: label, alt: label }).optional(),
});

export type HelpMedia = { kind: 'image' | 'gif' | 'video'; url: string; alt: string };
export type HelpTopic = Omit<z.infer<typeof schema>, 'media'> & { media?: HelpMedia };

function resolveMedia(
  media: z.infer<typeof schema>['media'],
  assets: ReadonlyMap<string, string>,
): HelpMedia | undefined {
  if (!media || !/^[a-zA-Z0-9][a-zA-Z0-9._-]*\.(png|jpg|jpeg|gif|mp4|m4v|mov)$/.test(media.file)) return;
  const url = assets.get(media.file);
  if (!url) return;
  const kind = media.file.endsWith('.gif') ? 'gif' : /\.(mp4|m4v|mov)$/.test(media.file) ? 'video' : 'image';
  return { kind, url, alt: media.alt };
}

// A manifest owns one topic. Invalid or duplicate registrations must not break startup.
export function helpCatalog(
  manifests: readonly string[],
  assets: ReadonlyMap<string, string> = new Map(),
): HelpTopic[] {
  const byId = new Map<string, HelpTopic | null>();
  for (const raw of manifests) {
    let json: unknown;
    try {
      json = JSON.parse(raw);
    } catch {
      continue;
    }
    const parsed = schema.safeParse(json);
    if (!parsed.success) continue;
    const item = parsed.data;
    if (item.platforms && !item.platforms.includes('windows')) continue;
    const media = resolveMedia(item.media, assets);
    if (!item.text && !media) continue;
    byId.set(item.id, byId.has(item.id) ? null : { ...item, media });
  }
  return [...byId.values()]
    .filter((item): item is HelpTopic => item !== null)
    .sort((a, b) => a.order - b.order || (a.id < b.id ? -1 : a.id === b.id ? 0 : 1));
}

export function topicsAt(catalog: readonly HelpTopic[], placement: HelpSlot) {
  return catalog.filter(item => item.slots.includes(placement));
}
