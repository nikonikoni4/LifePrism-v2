import type { Category } from '@bridge/activity';

// Only translate LifePrism's built-in seeds. User-picked colors and stored rows stay intact.
const originalDefaults: Record<string, [string, string]> = {
  'cat-work': ['#5B8FF9', '#3B82F6'],
  'cat-study': ['#5AD8A6', '#06B6D4'],
  'cat-entertainment': ['#F6BD16', '#22C55E'],
  'cat-other': ['#E8684A', '#EC4899'],
};
export const disabledColor = '#D1D5DB';

export function categoryColor(cat: Category) {
  const seed = originalDefaults[cat.id];
  return seed && cat.color === seed[0] ? seed[1] : cat.color;
}

// Same HSL lightness steps as LifeWatch's CategoryColorManager.
export function variant(base: string, index: number, count: number, app = false) {
  const [lo, hi] = app ? ([0.65, 0.88] as const) : ([0.4, 0.65] as const);
  const lightness = count <= 1 ? (app ? 0.75 : 0.55) : hi - ((hi - lo) * index) / (count - 1);
  const saturation = count <= 1 ? 1 : 1 - (0.15 * (count - 1 - index)) / count;
  return adjustHsl(base, (_, s) => [lightness, s * saturation], Math.floor);
}

export function childColor(parent: Category, child: Category, index: number, count: number) {
  if (!parent.enabled || !child.enabled) return disabledColor;
  const seed = originalDefaults[parent.id];
  const inherited =
    child.color === parent.color ||
    (child.id === 'subcat-' + parent.id.slice(4) + '-other' && child.color === seed?.[0]);
  return inherited ? variant(categoryColor(parent), index, count) : child.color;
}

const TAILWIND_500_TO_300: Record<string, string> = {
  '#EF4444': '#FCA5A5', // red-300
  '#F97316': '#FDBA74', // orange-300
  '#EAB308': '#FCD34D', // yellow-300
  '#22C55E': '#86EFAC', // green-300
  '#14B8A6': '#5EEAD4', // teal-300
  '#06B6D4': '#67E8F9', // cyan-300
  '#3B82F6': '#93C5FD', // blue-300
  '#6366F1': '#A5B4FC', // indigo-300
  '#A855F7': '#C4B5FD', // purple-300
  '#EC4899': '#F9A8D4', // pink-300
};
export const softenColor = (hex: string, mode: 'detail' | 'thumbnail' = 'detail'): string => {
  const normalizedColor = hex.toUpperCase();
  if (TAILWIND_500_TO_300[normalizedColor]) {
    return TAILWIND_500_TO_300[normalizedColor]!;
  }

  // LifeWatch used Python int() for thumbnails and Math.round for individual events.
  return adjustHsl(
    hex,
    (l, s) => [Math.min(0.78, 0.7 + l * 0.1), Math.min(0.55, Math.max(0.25, s * 0.6))],
    mode === 'thumbnail' ? Math.floor : Math.round,
  );
};

function adjustHsl(hex: string, adjust: (l: number, s: number) => [number, number], round = Math.round) {
  const color = hex.replace('#', '');
  if (color.length !== 6) return hex;

  try {
    const r = parseInt(color.slice(0, 2), 16) / 255;
    const g = parseInt(color.slice(2, 4), 16) / 255;
    const b = parseInt(color.slice(4, 6), 16) / 255;

    const max = Math.max(r, g, b);
    const min = Math.min(r, g, b);
    let h = 0,
      s = 0;
    const l = (max + min) / 2;

    if (max !== min) {
      const d = max - min;
      s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
      // Keep colorsys's operation order: even a tiny error can truncate to a different byte.
      const rc = (max - r) / d;
      const gc = (max - g) / d;
      const bc = (max - b) / d;
      h = (max === r ? bc - gc : max === g ? 2 + rc - bc : 4 + gc - rc) / 6;
      if (h < 0) h += 1;
    }

    const [newL, newS] = adjust(l, s);
    const hue2rgb = (p: number, q: number, t: number) => {
      if (t < 0) t += 1;
      if (t >= 1) t -= 1;
      if (t < 1 / 6) return p + (q - p) * t * 6;
      if (t < 1 / 2) return q;
      if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
      return p;
    };

    const q = newL <= 0.5 ? newL * (1 + newS) : newL + newS - newL * newS;
    const p = 2 * newL - q;
    const rNew = hue2rgb(p, q, h + 1 / 3);
    const gNew = hue2rgb(p, q, h);
    const bNew = hue2rgb(p, q, h - 1 / 3);

    return `#${round(rNew * 255)
      .toString(16)
      .padStart(2, '0')}${round(gNew * 255)
      .toString(16)
      .padStart(2, '0')}${round(bNew * 255)
      .toString(16)
      .padStart(2, '0')}`;
  } catch {
    return hex;
  }
}
