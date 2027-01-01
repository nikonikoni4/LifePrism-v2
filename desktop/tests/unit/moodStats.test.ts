import { describe, expect, it } from 'vitest';
import type { MoodEntryDto } from '@bridge/types';
import {
  getMoodEntryLabel,
  getMoodAmbientByScore,
  getMoodLabelByScore,
  getMoodStyleByScore,
} from '@renderer/features/mood/moodColor';
import {
  computeChartWindow,
  computeChartX,
  computeMoodTagStats,
  shiftChartAnchor,
} from '@renderer/features/mood/moodStats';
import {
  getAdaptiveInk,
  getRelativeLuminance,
  getSensoryMoodDescriptor,
  sampleAtmosphere,
  score100To10,
  score10To100,
} from '@renderer/features/mood/sensoryPalette';
import {
  createRipple,
  pointerToScore,
  stepMoodPhysics,
  stepRipples,
} from '@renderer/features/mood/sensoryPhysics';
import type { MetaphorId } from '@renderer/features/mood/sensoryTypes';

function makeEntry(overrides: Partial<MoodEntryDto>): MoodEntryDto {
  return {
    id: overrides.id ?? 'mood-1',
    score: overrides.score ?? 60,
    mood_words: overrides.mood_words ?? [],
    factors: overrides.factors ?? [],
    content: overrides.content ?? '',
    occurred_at: overrides.occurred_at ?? '2026-12-15T10:00:00.000000Z',
    created_at: overrides.created_at ?? '2026-12-15T10:00:00.000000Z',
    updated_at: overrides.updated_at ?? '2026-12-15T10:00:00.000000Z',
    updated_by: overrides.updated_by ?? 'win#a1b2c3d4e5f6',
    sync_seq: overrides.sync_seq ?? 1,
  };
}

describe('Mood color spectrum, sensory physics & chart statistics', () => {
  it('interpolates smooth score colors and clamps out-of-range inputs', () => {
    expect(getMoodLabelByScore(0)).toBe('非常不愉快');
    expect(getMoodLabelByScore(50)).toBe('不悲不喜');
    expect(getMoodLabelByScore(100)).toBe('非常愉快');
    expect(getMoodStyleByScore(-20).color).toBe('#4B49AC');
    expect(getMoodStyleByScore(150).color).toBe('#F97316');

    const lowAmbient = getMoodAmbientByScore(5);
    const highAmbient = getMoodAmbientByScore(95);
    expect(lowAmbient.isDark).toBe(true);
    expect(highAmbient.isDark).toBe(false);
  });

  it('maintains WCAG AA contrast and airy luminance across 0-10 for both 开帘 and 浅澜', () => {
    const metaphors: MetaphorId[] = ['curtain', 'waterline'];
    for (const metaphor of metaphors) {
      for (let s = 0; s <= 10; s += 0.5) {
        const atm = sampleAtmosphere(s, metaphor);
        const ink = getAdaptiveInk(atm);
        expect(ink.contrastRatio).toBeGreaterThanOrEqual(4.5);
      }
      const lowLum = getRelativeLuminance(sampleAtmosphere(0, metaphor).bgMid);
      const highLum = getRelativeLuminance(sampleAtmosphere(10, metaphor).bgMid);
      expect(lowLum).toBeGreaterThan(0.65);
      expect(highLum - lowLum).toBeLessThan(0.3);
    }
    expect(getSensoryMoodDescriptor(0.4).label).toBe('微沉');
    expect(getSensoryMoodDescriptor(5.2).label).toBe('平澜');
    expect(getSensoryMoodDescriptor(9.6).label).toBe('晴暖');
  });

  it('maps pointer X purely horizontally and converts 0.0-10.0 <-> 0-100 losslessly', () => {
    const rect = { left: 0, top: 0, width: 1000, height: 800 };
    for (const metaphor of ['curtain', 'waterline'] as MetaphorId[]) {
      expect(pointerToScore(50, 120, rect, metaphor)).toBe(0);
      expect(pointerToScore(950, 680, rect, metaphor)).toBe(10);
      expect(pointerToScore(500, 180, rect, metaphor)).toBe(5);
      expect(pointerToScore(500, 640, rect, metaphor)).toBe(5);
    }
    for (let i = 0; i <= 100; i++) {
      expect(score10To100(score100To10(i))).toBe(i);
    }
  });

  it('converges spring-damper physics smoothly and decays ripples naturally', () => {
    let state = { current: 2.0, target: 8.5, velocity: 0 };
    for (let i = 0; i < 180; i++) {
      state = stepMoodPhysics(state, 1 / 60, 'curtain');
      expect(Number.isNaN(state.current)).toBe(false);
      expect(state.current).toBeGreaterThanOrEqual(0);
      expect(state.current).toBeLessThanOrEqual(10);
    }
    expect(Math.abs(state.current - 8.5)).toBeLessThan(0.05);

    let ripples = [createRipple(200, 400, 1.2, false)];
    const initialRadius = ripples[0]!.radius;
    for (let i = 0; i < 12; i++) {
      ripples = stepRipples(ripples, 1 / 60);
    }
    expect(ripples).toHaveLength(1);
    expect(ripples[0]!.radius).toBeGreaterThan(initialRadius);

    for (let i = 0; i < 400; i++) {
      ripples = stepRipples(ripples, 1 / 60);
    }
    expect(ripples).toHaveLength(0);
  });

  it('computes distinct X positions for multiple entries on the same local day', () => {
    const anchor = new Date(2026, 11, 15, 12, 0, 0);
    const win = computeChartWindow('month', anchor);
    const morning = new Date(2026, 11, 15, 8, 0, 0).getTime();
    const evening = new Date(2026, 11, 15, 22, 0, 0).getTime();

    const xMorning = computeChartX(morning, win, 'month', 500, 36, 24, true);
    const xEvening = computeChartX(evening, win, 'month', 500, 36, 24, true);
    expect(xEvening).toBeGreaterThan(xMorning);
  });

  it('shifts week/month/year chart anchors deterministically', () => {
    const anchor = new Date(2026, 11, 15);
    const prevMonth = shiftChartAnchor(anchor, 'month', -1);
    expect(prevMonth.getFullYear()).toBe(2026);
    expect(prevMonth.getMonth()).toBe(10);

    const nextYear = shiftChartAnchor(anchor, 'year', 1);
    expect(nextYear.getFullYear()).toBe(2027);
  });

  it('aggregates strictly mood-internal word and factor counts sorted descending', () => {
    const entries: MoodEntryDto[] = [
      makeEntry({ id: '1', mood_words: ['难受', '疲惫'], factors: ['工作', '睡眠'] }),
      makeEntry({ id: '2', mood_words: ['难受'], factors: ['工作', '健康'] }),
      makeEntry({ id: '3', mood_words: ['宁静'], factors: ['睡眠'] }),
    ];

    expect(computeMoodTagStats(entries, 'words')).toEqual([
      { name: '难受', count: 2 },
      { name: '宁静', count: 1 },
      { name: '疲惫', count: 1 },
    ]);
    expect(computeMoodTagStats(entries, 'factors')).toEqual([
      { name: '工作', count: 2 },
      { name: '睡眠', count: 2 },
      { name: '健康', count: 1 },
    ]);
  });
});

it('uses the selected mood words or the original canvas description on saved entries', () => {
  expect(getMoodEntryLabel(64, [])).toBe('舒朗');
  expect(getMoodEntryLabel(90, ['宁静'])).toBe('宁静');
  expect(getMoodEntryLabel(48, ['喜悦', '沉思'])).toBe('喜悦 · 沉思');
  for (let score = 0; score <= 100; score++) {
    expect(getMoodEntryLabel(score, [])).toBe(getSensoryMoodDescriptor(score100To10(score)).label);
  }
});
