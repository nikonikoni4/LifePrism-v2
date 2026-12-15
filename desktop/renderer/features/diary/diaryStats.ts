import type { DiaryEntryDto } from '@bridge/types';

export type HeatmapLevel = 0 | 1 | 2 | 3 | 4;

export interface StreakStats {
  currentStreak: number;
  longestStreak: number;
  totalEntries: number;
  totalWords: number;
  isWrittenToday: boolean;
  activeStreakDates: Set<string>;
}

export interface CalendarCell {
  dateKey: string;
  day: number;
  inCurrentMonth: boolean;
}

export interface QuarterCell {
  dateKey: string;
  isFuture: boolean;
}

export interface ChineseDateInfo {
  year: number;
  month: number;
  day: number;
  weekday: string;
  fullLabel: string;
  shortLabel: string;
  romanMonth: string;
}

const WEEKDAYS_ZH = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
const ROMAN_MONTHS = ['I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII', 'IX', 'X', 'XI', 'XII'];

export function normalizeLf(text: string): string {
  return text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
}

export function formatDateKey(date: Date): string {
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const day = String(date.getDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

export function parseDateKey(dateKey: string): Date {
  const parts = dateKey.split('-').map(Number);
  return new Date(parts[0] ?? 2026, (parts[1] ?? 1) - 1, parts[2] ?? 1);
}

export function shiftDateKey(dateKey: string, deltaDays: number): string {
  const date = parseDateKey(dateKey);
  date.setDate(date.getDate() + deltaDays);
  return formatDateKey(date);
}

export function formatChineseDate(dateKey: string): ChineseDateInfo {
  const date = parseDateKey(dateKey);
  const year = date.getFullYear();
  const month = date.getMonth() + 1;
  const day = date.getDate();
  const weekday = WEEKDAYS_ZH[date.getDay()] ?? '';
  return {
    year,
    month,
    day,
    weekday,
    fullLabel: `${year}年${month}月${day}日`,
    shortLabel: `${month}月${day}日`,
    romanMonth: ROMAN_MONTHS[month - 1] ?? 'I',
  };
}

/**
 * Matches backend `count_words(content_md)`: counts all non-whitespace characters
 * so client live counter and backend persisted `word_count` always agree.
 */
export function countDiaryWords(contentMd: string): number {
  let count = 0;
  for (const ch of contentMd) {
    if (!/\s/.test(ch)) {
      count += 1;
    }
  }
  return count;
}

function stripMarkdownInline(raw: string): string {
  return raw
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^#{1,6}\s+/, '')
    .replace(/^\s*>\s?/, '')
    .replace(/^\s*(?:[-*+]|\d+\.)\s+(?:\[[ xX]\]\s+)?/, '')
    .replace(/[*_~`]+/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

/**
 * Derive a clean plain-text preview snippet from the leading characters of pure Markdown content
 * for sidebar lists, search results, and summary cards (never a hardcoded `X月X日随笔`).
 */
export function deriveDiaryDisplayTitle(contentMd: string, _dateKey?: string): string {
  const normalized = normalizeLf(contentMd);
  const cleanedLines: string[] = [];

  for (const rawLine of normalized.split('\n')) {
    const trimmed = rawLine.trim();
    if (!trimmed) continue;
    if (/^(?:-{3,}|\*{3,}|_{3,})$/.test(trimmed)) continue;

    const headingMatch = /^#{1,6}\s+(.+?)\s*#*$/.exec(trimmed);
    if (cleanedLines.length === 0 && headingMatch?.[1]) {
      const heading = stripMarkdownInline(headingMatch[1]);
      if (heading) return heading.slice(0, 40);
    }

    const plain = stripMarkdownInline(trimmed);
    if (plain) {
      cleanedLines.push(plain);
      if (cleanedLines.join(' ').length >= 40) {
        break;
      }
    }
  }

  const snippet = cleanedLines.join(' ').trim();
  return snippet ? snippet.slice(0, 40) : '暂无正文';
}

export function getHeatmapLevel(wordCount: number): HeatmapLevel {
  if (wordCount <= 0) return 0;
  if (wordCount < 100) return 1;
  if (wordCount < 300) return 2;
  if (wordCount < 600) return 3;
  return 4;
}

export const HEATMAP_LEVEL_LABELS: Record<HeatmapLevel, string> = {
  0: '未记录',
  1: '1 - 99 字',
  2: '100 - 299 字',
  3: '300 - 599 字',
  4: '600 字以上',
};

export function calculateStreakStats(
  entriesByDate: Record<string, DiaryEntryDto>,
  todayKey: string,
): StreakStats {
  const writtenDates = Object.values(entriesByDate)
    .filter((entry) => entry && entry.word_count > 0)
    .map((entry) => entry.date)
    .sort();

  const writtenSet = new Set(writtenDates);
  const totalEntries = writtenDates.length;
  const totalWords = Object.values(entriesByDate).reduce(
    (sum, entry) => sum + (entry && entry.word_count > 0 ? entry.word_count : 0),
    0,
  );

  let longestStreak = 0;
  let running = 0;
  let prevKey: string | null = null;
  for (const dateKey of writtenDates) {
    if (prevKey && shiftDateKey(prevKey, 1) === dateKey) {
      running += 1;
    } else {
      running = 1;
    }
    if (running > longestStreak) {
      longestStreak = running;
    }
    prevKey = dateKey;
  }

  const isWrittenToday = writtenSet.has(todayKey);
  const yesterdayKey = shiftDateKey(todayKey, -1);
  const activeStreakDates = new Set<string>();
  let currentStreak = 0;

  let cursor: string | null = isWrittenToday
    ? todayKey
    : writtenSet.has(yesterdayKey)
      ? yesterdayKey
      : null;

  while (cursor && writtenSet.has(cursor)) {
    activeStreakDates.add(cursor);
    currentStreak += 1;
    cursor = shiftDateKey(cursor, -1);
  }

  return {
    currentStreak,
    longestStreak,
    totalEntries,
    totalWords,
    isWrittenToday,
    activeStreakDates,
  };
}

export function getMonthCalendarCells(year: number, monthIndex: number): CalendarCell[] {
  const firstDay = new Date(year, monthIndex, 1);
  const daysInMonth = new Date(year, monthIndex + 1, 0).getDate();
  const startOffset = (firstDay.getDay() + 6) % 7;
  const totalCells = startOffset + daysInMonth <= 35 ? 35 : 42;

  const cells: CalendarCell[] = [];
  for (let i = 0; i < totalCells; i += 1) {
    const cellDate = new Date(year, monthIndex, 1 + (i - startOffset));
    cells.push({
      dateKey: formatDateKey(cellDate),
      day: cellDate.getDate(),
      inCurrentMonth: cellDate.getMonth() === monthIndex && cellDate.getFullYear() === year,
    });
  }
  return cells;
}

export function getQuarterHeatmapWeeks(todayKey: string, weeksCount = 12): QuarterCell[][] {
  const today = parseDateKey(todayKey);
  const todayMonOffset = (today.getDay() + 6) % 7;
  const currentWeekMonday = new Date(today);
  currentWeekMonday.setDate(today.getDate() - todayMonOffset);

  const startMonday = new Date(currentWeekMonday);
  startMonday.setDate(currentWeekMonday.getDate() - (weeksCount - 1) * 7);

  const weeks: QuarterCell[][] = [];
  for (let w = 0; w < weeksCount; w += 1) {
    const col: QuarterCell[] = [];
    for (let d = 0; d < 7; d += 1) {
      const cellDate = new Date(startMonday);
      cellDate.setDate(startMonday.getDate() + w * 7 + d);
      const dateKey = formatDateKey(cellDate);
      col.push({
        dateKey,
        isFuture: dateKey > todayKey,
      });
    }
    weeks.push(col);
  }
  return weeks;
}
