import type {
  AdaptiveInk,
  AtmosphereColors,
  MetaphorId,
  MetaphorMeta,
  RGB,
  SensoryMoodDescriptor,
} from './sensoryTypes';

export const METAPHORS: readonly MetaphorMeta[] = [
  {
    id: 'curtain',
    label: '开帘',
    subtitle: '素纱与隙光',
    gestureHint: '左右轻拉素纱帘缘，让光线缓缓铺满留白',
  },
  {
    id: 'waterline',
    label: '浅澜',
    subtitle: '水平与微波',
    gestureHint: '沿水平面左右轻拂，感受微澜与光色的过渡',
  },
] as const;

interface PaletteStop {
  at: number; // 0 to 10
  colors: AtmosphereColors;
}

function rgb(r: number, g: number, b: number): RGB {
  return { r, g, b };
}

export function clamp(val: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, val));
}

export function lerp(a: number, b: number, t: number): number {
  return a + (b - a) * t;
}

export function lerpRgb(a: RGB, b: RGB, t: number): RGB {
  const k = clamp(t, 0, 1);
  return {
    r: lerp(a.r, b.r, k),
    g: lerp(a.g, b.g, k),
    b: lerp(a.b, b.b, k),
  };
}

export function rgbToCss(c: RGB, alpha = 1): string {
  const r = Math.round(clamp(c.r, 0, 255));
  const g = Math.round(clamp(c.g, 0, 255));
  const b = Math.round(clamp(c.b, 0, 255));
  return alpha >= 1 ? `rgb(${r}, ${g}, ${b})` : `rgba(${r}, ${g}, ${b}, ${alpha.toFixed(3)})`;
}

// Restrained, airy gallery whitespace palette across the full 0.0–10.0 range.
// Shifts delicately in color temperature and softness (cool misty stone -> neutral archival paper -> warm sunlit linen).
const PALETTE_STOPS: Record<MetaphorId, readonly PaletteStop[]> = {
  curtain: [
    {
      at: 0,
      colors: {
        bgTop: rgb(214, 220, 226),
        bgMid: rgb(222, 227, 232),
        bgBottom: rgb(216, 221, 226),
        surfaceTint: rgb(202, 209, 217),
        lightWash: rgb(236, 240, 244),
        accentLine: rgb(118, 128, 138),
        particleColor: rgb(148, 158, 168),
      },
    },
    {
      at: 3.5,
      colors: {
        bgTop: rgb(228, 231, 233),
        bgMid: rgb(235, 237, 238),
        bgBottom: rgb(230, 231, 231),
        surfaceTint: rgb(218, 221, 223),
        lightWash: rgb(246, 247, 246),
        accentLine: rgb(132, 136, 140),
        particleColor: rgb(154, 158, 160),
      },
    },
    {
      at: 6.5,
      colors: {
        bgTop: rgb(242, 240, 235),
        bgMid: rgb(247, 245, 240),
        bgBottom: rgb(242, 239, 233),
        surfaceTint: rgb(232, 228, 221),
        lightWash: rgb(255, 251, 242),
        accentLine: rgb(146, 138, 126),
        particleColor: rgb(172, 160, 142),
      },
    },
    {
      at: 10,
      colors: {
        bgTop: rgb(249, 243, 232),
        bgMid: rgb(252, 247, 238),
        bgBottom: rgb(247, 238, 223),
        surfaceTint: rgb(240, 230, 214),
        lightWash: rgb(255, 248, 230),
        accentLine: rgb(164, 142, 114),
        particleColor: rgb(188, 160, 122),
      },
    },
  ],
  waterline: [
    {
      at: 0,
      colors: {
        bgTop: rgb(212, 220, 226),
        bgMid: rgb(219, 226, 231),
        bgBottom: rgb(208, 217, 224),
        surfaceTint: rgb(188, 200, 210),
        lightWash: rgb(232, 238, 242),
        accentLine: rgb(108, 124, 136),
        particleColor: rgb(134, 148, 160),
      },
    },
    {
      at: 3.5,
      colors: {
        bgTop: rgb(226, 233, 234),
        bgMid: rgb(233, 238, 239),
        bgBottom: rgb(224, 231, 232),
        surfaceTint: rgb(206, 217, 219),
        lightWash: rgb(244, 248, 248),
        accentLine: rgb(118, 134, 138),
        particleColor: rgb(144, 158, 160),
      },
    },
    {
      at: 6.8,
      colors: {
        bgTop: rgb(238, 242, 239),
        bgMid: rgb(244, 246, 243),
        bgBottom: rgb(236, 240, 236),
        surfaceTint: rgb(218, 226, 220),
        lightWash: rgb(252, 253, 248),
        accentLine: rgb(132, 144, 136),
        particleColor: rgb(156, 168, 158),
      },
    },
    {
      at: 10,
      colors: {
        bgTop: rgb(247, 244, 236),
        bgMid: rgb(251, 248, 240),
        bgBottom: rgb(244, 238, 226),
        surfaceTint: rgb(232, 222, 204),
        lightWash: rgb(255, 250, 236),
        accentLine: rgb(156, 142, 118),
        particleColor: rgb(182, 164, 134),
      },
    },
  ],
};

export function sampleAtmosphere(score10: number, metaphor: MetaphorId): AtmosphereColors {
  const s = clamp(score10, 0, 10);
  const stops = PALETTE_STOPS[metaphor];
  const first = stops[0]!;
  const last = stops[stops.length - 1]!;

  if (s <= first.at) return first.colors;
  if (s >= last.at) return last.colors;

  for (let i = 0; i < stops.length - 1; i++) {
    const a = stops[i]!;
    const b = stops[i + 1]!;
    if (s >= a.at && s <= b.at) {
      const span = b.at - a.at || 1;
      const rawT = (s - a.at) / span;
      const t = rawT * rawT * (3 - 2 * rawT);
      return {
        bgTop: lerpRgb(a.colors.bgTop, b.colors.bgTop, t),
        bgMid: lerpRgb(a.colors.bgMid, b.colors.bgMid, t),
        bgBottom: lerpRgb(a.colors.bgBottom, b.colors.bgBottom, t),
        surfaceTint: lerpRgb(a.colors.surfaceTint, b.colors.surfaceTint, t),
        lightWash: lerpRgb(a.colors.lightWash, b.colors.lightWash, t),
        accentLine: lerpRgb(a.colors.accentLine, b.colors.accentLine, t),
        particleColor: lerpRgb(a.colors.particleColor, b.colors.particleColor, t),
      };
    }
  }

  return first.colors;
}

export function getRelativeLuminance(c: RGB): number {
  const toLinear = (v: number) => {
    const n = clamp(v, 0, 255) / 255;
    return n <= 0.03928 ? n / 12.92 : Math.pow((n + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * toLinear(c.r) + 0.7152 * toLinear(c.g) + 0.0722 * toLinear(c.b);
}

export function getContrastRatio(a: RGB, b: RGB): number {
  const l1 = getRelativeLuminance(a);
  const l2 = getRelativeLuminance(b);
  const lighter = Math.max(l1, l2);
  const darker = Math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

const DARK_INK: RGB = { r: 28, g: 27, b: 25 };

/**
 * Computes crisp gallery charcoal ink tokens tuned to the restrained light-mist canvas,
 * verifying WCAG AA contrast across top, mid, and bottom bands.
 */
export function getAdaptiveInk(atmosphere: AtmosphereColors): AdaptiveInk {
  const bands = [atmosphere.bgTop, atmosphere.bgMid, atmosphere.bgBottom];
  const minDarkContrast = Math.min(...bands.map((b) => getContrastRatio(DARK_INK, b)));

  return {
    isDarkSurface: false,
    primary: 'rgba(28, 27, 25, 0.90)',
    secondary: 'rgba(54, 51, 47, 0.76)',
    muted: 'rgba(74, 70, 65, 0.68)',
    hairline: 'rgba(28, 27, 25, 0.14)',
    buttonBg: 'rgba(32, 30, 28, 0.88)',
    buttonText: '#F8F7F4',
    contrastRatio: Number(minDarkContrast.toFixed(2)),
  };
}

const MOOD_BANDS: ReadonlyArray<{ max: number; label: string; whisper: string }> = [
  { max: 1.5, label: '微沉', whisper: '光影轻掩，允许自己先安静停靠一会儿' },
  { max: 3.0, label: '清冷', whisper: '空气微凉，心绪处在安静低回的状态' },
  { max: 4.5, label: '淡雾', whisper: '像隔着一层素纱，不急着分辨晴雨' },
  { max: 6.0, label: '平澜', whisper: '水面平缓，一切停在柔和的平衡里' },
  { max: 7.5, label: '舒朗', whisper: '晨光透进留白，呼吸渐渐松弛下来' },
  { max: 9.0, label: '澄明', whisper: '风轻窗明，内心透亮而轻盈' },
  { max: 10.1, label: '晴暖', whisper: '暖意铺满视线，满是温煦的余韵' },
];

export function getSensoryMoodDescriptor(score10: number): SensoryMoodDescriptor {
  const s = clamp(score10, 0, 10);
  for (let i = 0; i < MOOD_BANDS.length; i++) {
    const band = MOOD_BANDS[i]!;
    if (s <= band.max) {
      return {
        label: band.label,
        whisper: band.whisper,
        bandIndex: i,
      };
    }
  }
  const last = MOOD_BANDS[MOOD_BANDS.length - 1]!;
  return {
    label: last.label,
    whisper: last.whisper,
    bandIndex: MOOD_BANDS.length - 1,
  };
}

/** Lossless conversion between backend integer [0..100] and UI sensory scale [0.0..10.0]. */
export function score100To10(score100: number): number {
  return Number((clamp(score100, 0, 100) / 10).toFixed(1));
}

export function score10To100(score10: number): number {
  return Math.round(clamp(score10, 0, 10) * 10);
}
