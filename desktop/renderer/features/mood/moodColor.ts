import { getSensoryMoodDescriptor, score100To10 } from './sensoryPalette';
import type { LucideIcon } from 'lucide-react';
import {
  Book,
  Camera,
  Cloud,
  Coffee,
  Flame,
  Frown,
  Gamepad,
  Ghost,
  Heart,
  Meh,
  Moon,
  Music,
  ShieldAlert,
  Smile,
  Sparkles,
  Star,
  Sun,
  Wind,
  Zap,
} from 'lucide-react';

export interface MoodColorPoint {
  p: number;
  label: string;
  color: string;
  bg: string;
}

/** Exact 7-point Apple State of Mind / LifeWatch-AI mood color scale (0..100). */
export const MOOD_COLOR_POINTS: readonly MoodColorPoint[] = [
  { p: 0, label: '非常不愉快', color: '#4B49AC', bg: '#EBEBFF' },
  { p: 17, label: '不愉快', color: '#3F51B5', bg: '#E8EAF6' },
  { p: 33, label: '有点不愉快', color: '#63B3ED', bg: '#EBF8FF' },
  { p: 50, label: '不悲不喜', color: '#94A3B8', bg: '#F1F5F9' },
  { p: 67, label: '有点愉快', color: '#4ADE80', bg: '#F0FDF4' },
  { p: 83, label: '愉快', color: '#FACC15', bg: '#FEFCE8' },
  { p: 100, label: '非常愉快', color: '#F97316', bg: '#FFF7ED' },
];

/** Present-view ambient background palette aligned with original EmotionView mood atmospheres. */
const AMBIENT_POINTS: readonly { p: number; bg: string; glow: string }[] = [
  { p: 0, bg: '#52525b', glow: '#3f3f46' },
  { p: 20, bg: '#8589c9', glow: '#6366f1' },
  { p: 38, bg: '#a5b4fc', glow: '#818cf8' },
  { p: 50, bg: '#cbd5e1', glow: '#94a3b8' },
  { p: 72, bg: '#d1fae5', glow: '#6ee7b7' },
  { p: 100, bg: '#fed7aa', glow: '#fdba74' },
];

export const MOOD_SCALE_TICKS: readonly { score: number; label: string }[] = [
  { score: 0, label: '非常不愉快' },
  { score: 25, label: '不愉快' },
  { score: 50, label: '不悲不喜' },
  { score: 75, label: '愉快' },
  { score: 100, label: '非常愉快' },
];

export const MOOD_ICON_MAP: Readonly<Record<string, LucideIcon>> = {
  Sun,
  Wind,
  Cloud,
  Moon,
  Heart,
  Flame,
  ShieldAlert,
  Sparkles,
  Zap,
  Ghost,
  Star,
  Coffee,
  Music,
  Book,
  Camera,
  Gamepad,
  Smile,
  Meh,
  Frown,
};

export const MOOD_ICON_OPTIONS: readonly string[] = [
  'Sun',
  'Wind',
  'Cloud',
  'Moon',
  'Heart',
  'Flame',
  'ShieldAlert',
  'Sparkles',
  'Star',
  'Zap',
  'Ghost',
  'Coffee',
  'Music',
  'Book',
  'Camera',
  'Gamepad',
  'Smile',
  'Meh',
  'Frown',
];

export const MOOD_COLOR_OPTIONS: readonly string[] = [
  '#fed7aa',
  '#d1fae5',
  '#cbd5e1',
  '#fb7185',
  '#6366f1',
  '#a5b4fc',
  '#52525b',
  '#fde047',
  '#93c5fd',
  '#fecaca',
  '#d9f99d',
  '#99f6e4',
  '#bae6fd',
  '#c7d2fe',
  '#e9d5ff',
  '#fbcfe8',
];

export function clampMoodScore(score: number): number {
  if (!Number.isFinite(score)) return 50;
  return Math.max(0, Math.min(100, Math.round(score)));
}

export function interpolateHexColor(color1: string, color2: string, factor: number): string {
  const f = Math.max(0, Math.min(1, factor));
  const r1 = parseInt(color1.substring(1, 3), 16);
  const g1 = parseInt(color1.substring(3, 5), 16);
  const b1 = parseInt(color1.substring(5, 7), 16);

  const r2 = parseInt(color2.substring(1, 3), 16);
  const g2 = parseInt(color2.substring(3, 5), 16);
  const b2 = parseInt(color2.substring(5, 7), 16);

  const r = Math.round(r1 + f * (r2 - r1));
  const g = Math.round(g1 + f * (g2 - g1));
  const b = Math.round(b1 + f * (b2 - b1));

  return `#${((1 << 24) + (r << 16) + (g << 8) + b).toString(16).slice(1).toUpperCase()}`;
}

export function isHexDark(hex: string): boolean {
  const clean = hex.startsWith('#') ? hex.slice(1) : hex;
  if (clean.length !== 6) return false;
  const r = parseInt(clean.slice(0, 2), 16);
  const g = parseInt(clean.slice(2, 4), 16);
  const b = parseInt(clean.slice(4, 6), 16);
  // Relative perceptual luminance (YIQ)
  const luminance = (r * 299 + g * 587 + b * 114) / 1000;
  return luminance < 148;
}

// A saved entry keeps the canvas wording. Chart scale labels describe the scale only.
export function getMoodEntryLabel(score: number, words: readonly string[]): string {
  return words.join(' · ') || getSensoryMoodDescriptor(score100To10(score)).label;
}

export function getMoodLabelByScore(score: number): string {
  const clamped = clampMoodScore(score);
  let nearest = MOOD_COLOR_POINTS[0]!;
  let bestDist = Math.abs(clamped - nearest.p);
  for (const pt of MOOD_COLOR_POINTS) {
    const dist = Math.abs(clamped - pt.p);
    if (dist < bestDist) {
      bestDist = dist;
      nearest = pt;
    }
  }
  return nearest.label;
}

export function getMoodStyleByScore(score: number): {
  bg: string;
  color: string;
  label: string;
  isDark: boolean;
} {
  const clamped = clampMoodScore(score);
  let lower = MOOD_COLOR_POINTS[0]!;
  let upper = MOOD_COLOR_POINTS[MOOD_COLOR_POINTS.length - 1]!;

  for (let i = 0; i < MOOD_COLOR_POINTS.length - 1; i++) {
    const curr = MOOD_COLOR_POINTS[i]!;
    const next = MOOD_COLOR_POINTS[i + 1]!;
    if (clamped >= curr.p && clamped <= next.p) {
      lower = curr;
      upper = next;
      break;
    }
  }

  const range = upper.p - lower.p;
  const factor = range === 0 ? 0 : (clamped - lower.p) / range;
  const color = interpolateHexColor(lower.color, upper.color, factor);
  const bg = interpolateHexColor(lower.bg, upper.bg, factor);

  return {
    bg,
    color,
    label: getMoodLabelByScore(clamped),
    isDark: isHexDark(color),
  };
}

export function getMoodAmbientByScore(score: number): {
  bg: string;
  glow: string;
  accentColor: string;
  isDark: boolean;
  label: string;
} {
  const clamped = clampMoodScore(score);
  let lower = AMBIENT_POINTS[0]!;
  let upper = AMBIENT_POINTS[AMBIENT_POINTS.length - 1]!;

  for (let i = 0; i < AMBIENT_POINTS.length - 1; i++) {
    const curr = AMBIENT_POINTS[i]!;
    const next = AMBIENT_POINTS[i + 1]!;
    if (clamped >= curr.p && clamped <= next.p) {
      lower = curr;
      upper = next;
      break;
    }
  }

  const range = upper.p - lower.p;
  const factor = range === 0 ? 0 : (clamped - lower.p) / range;
  const bg = interpolateHexColor(lower.bg, upper.bg, factor);
  const glow = `${interpolateHexColor(lower.glow, upper.glow, factor)}99`;
  const style = getMoodStyleByScore(clamped);

  return {
    bg,
    glow,
    accentColor: style.color,
    isDark: isHexDark(bg),
    label: style.label,
  };
}
