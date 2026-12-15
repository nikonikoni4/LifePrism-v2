import { describe, expect, it } from 'vitest';
import type { DiaryEntryDto } from '@bridge/types';
import {
  calculateStreakStats,
  countDiaryWords,
  deriveDiaryDisplayTitle,
  getHeatmapLevel,
  getMonthCalendarCells,
  getQuarterHeatmapWeeks,
} from '@renderer/features/diary/diaryStats';

function entry(date: string, wordCount: number): DiaryEntryDto {
  return {
    date,
    content_md: 'x'.repeat(wordCount),
    content_hash: 'h',
    word_count: wordCount,
    created_at: '2026-12-15T00:00:00.000000Z',
    updated_at: '2026-12-15T00:00:00.000000Z',
    updated_by: 'win-test',
    sync_seq: 1,
    instance_id: 'win-test',
  };
}

describe('diaryStats utilities', () => {
  it('counts non-whitespace chars matching backend count_words', () => {
    expect(countDiaryWords('')).toBe(0);
    expect(countDiaryWords('   \n\t  ')).toBe(0);
    expect(countDiaryWords('# 标题\n你好 world')).toBe(10);
  });

  it('derives sidebar preview snippet from leading diary content without hardcoded date title', () => {
    expect(deriveDiaryDisplayTitle('# 冬日散步\n今天很安静', '2026-12-15')).toBe('冬日散步');
    expect(deriveDiaryDisplayTitle('直接开始写正文', '2026-12-15')).toBe('直接开始写正文');
    expect(deriveDiaryDisplayTitle('**测试**日记内容\n第二行补充', '2026-12-15')).toBe(
      '测试日记内容 第二行补充',
    );
    expect(deriveDiaryDisplayTitle('   \n  ', '2026-12-15')).toBe('暂无正文');
  });

  it('computes streaks and 5-tier heatmap levels accurately', () => {
    expect(getHeatmapLevel(0)).toBe(0);
    expect(getHeatmapLevel(50)).toBe(1);
    expect(getHeatmapLevel(180)).toBe(2);
    expect(getHeatmapLevel(450)).toBe(3);
    expect(getHeatmapLevel(900)).toBe(4);

    const stats = calculateStreakStats(
      {
        '2026-12-10': entry('2026-12-10', 120),
        '2026-12-11': entry('2026-12-11', 200),
        '2026-12-13': entry('2026-12-13', 150),
        '2026-12-14': entry('2026-12-14', 320),
        '2026-12-15': entry('2026-12-15', 100),
      },
      '2026-12-15',
    );
    expect(stats.currentStreak).toBe(3);
    expect(stats.longestStreak).toBe(3);
    expect(stats.totalEntries).toBe(5);
    expect(stats.totalWords).toBe(890);
    expect(stats.isWrittenToday).toBe(true);
  });

  it('builds Monday-first month grid and 12-week quarter matrix', () => {
    const cells = getMonthCalendarCells(2026, 11);
    expect(cells.length === 35 || cells.length === 42).toBe(true);
    expect(cells.some((c) => c.dateKey === '2026-12-15' && c.inCurrentMonth)).toBe(true);

    const weeks = getQuarterHeatmapWeeks('2026-12-15', 12);
    expect(weeks).toHaveLength(12);
    expect(weeks[0]).toHaveLength(7);
  });
});
