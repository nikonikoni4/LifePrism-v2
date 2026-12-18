import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  canonicalUtcSchema,
  isoTimestampSchema,
  localDateSchema,
} from '@bridge/schemas';
import { computeChartWindow } from '@renderer/features/mood/moodStats';
import {
  dateTimeLocalInputToIso,
  formatLocalClock,
  formatLocalDateKey,
  formatLocalDateTime,
  formatLocalMonthDayTime,
  isCanonicalUtcIso,
  isValidLocalDateKey,
  isoToLocalDateKey,
  parseUtcIso,
  toDateTimeLocalInputValue,
} from '@renderer/shared/time';

interface TimeCanonicalFixture {
  fixture_version: number;
  canonical_utc_valid: string[];
  canonical_utc_invalid: string[];
  offset_iso_normalize: Array<{ input: string; expected_utc: string }>;
  offset_iso_invalid: string[];
  local_date_valid: string[];
  local_date_invalid: string[];
}

const FIXTURE_PATH = resolve(__dirname, '..', '..', '..', 'contracts', 'fixtures', 'time_canonical_v1.json');
const FIXTURE = JSON.parse(readFileSync(FIXTURE_PATH, 'utf-8')) as TimeCanonicalFixture;

describe('Cross-language time golden fixture & renderer/shared/time helpers', () => {
  it('matches contracts/fixtures/time_canonical_v1.json across both renderer/shared/time and bridge/schemas', () => {
    expect(FIXTURE.fixture_version).toBe(1);

    for (const validUtc of FIXTURE.canonical_utc_valid) {
      expect(isCanonicalUtcIso(validUtc), `valid canonical UTC: ${validUtc}`).toBe(true);
      expect(parseUtcIso(validUtc), `parseUtcIso valid: ${validUtc}`).not.toBeNull();
      expect(canonicalUtcSchema.safeParse(validUtc).success, `zod canonical valid: ${validUtc}`).toBe(
        true,
      );
      expect(isoTimestampSchema.safeParse(validUtc).success, `zod offset valid: ${validUtc}`).toBe(
        true,
      );
    }

    for (const invalidUtc of FIXTURE.canonical_utc_invalid) {
      expect(isCanonicalUtcIso(invalidUtc), `invalid canonical UTC: ${invalidUtc}`).toBe(false);
      expect(
        canonicalUtcSchema.safeParse(invalidUtc).success,
        `zod canonical invalid: ${invalidUtc}`,
      ).toBe(false);
    }

    for (const { input, expected_utc } of FIXTURE.offset_iso_normalize) {
      const parsed = parseUtcIso(input);
      expect(parsed, `offset parse: ${input}`).not.toBeNull();
      expect(parsed!.getTime()).toBe(Date.parse(expected_utc));
      expect(isoTimestampSchema.safeParse(input).success, `zod offset valid: ${input}`).toBe(true);
    }

    for (const invalidOffset of FIXTURE.offset_iso_invalid) {
      expect(parseUtcIso(invalidOffset), `invalid offset: ${invalidOffset}`).toBeNull();
      expect(
        isoTimestampSchema.safeParse(invalidOffset).success,
        `zod offset invalid: ${invalidOffset}`,
      ).toBe(false);
    }

    for (const validDate of FIXTURE.local_date_valid) {
      expect(isValidLocalDateKey(validDate), `valid local date: ${validDate}`).toBe(true);
      expect(localDateSchema.safeParse(validDate).success, `zod local date valid: ${validDate}`).toBe(
        true,
      );
    }

    for (const invalidDate of FIXTURE.local_date_invalid) {
      expect(isValidLocalDateKey(invalidDate), `invalid local date: ${invalidDate}`).toBe(false);
      expect(
        localDateSchema.safeParse(invalidDate).success,
        `zod local date invalid: ${invalidDate}`,
      ).toBe(false);
    }
  });

  it('converts UTC instants to local timezone fields cleanly (never slices raw UTC strings)', () => {
    const utcIso = '2026-05-01T17:30:45.123456Z';
    const dt = new Date(utcIso);
    const pad2 = (n: number) => String(n).padStart(2, '0');
    const expectedDate = `${dt.getFullYear()}-${pad2(dt.getMonth() + 1)}-${pad2(dt.getDate())}`;
    const expectedTime = `${pad2(dt.getHours())}:${pad2(dt.getMinutes())}:${pad2(dt.getSeconds())}`;

    expect(isoToLocalDateKey(utcIso)).toBe(expectedDate);
    expect(formatLocalDateKey(dt)).toBe(expectedDate);
    expect(formatLocalDateTime(utcIso, { seconds: true })).toBe(`${expectedDate} ${expectedTime}`);
    expect(formatLocalDateTime(utcIso)).toBe(`${expectedDate} ${expectedTime.slice(0, 5)}`);
    expect(formatLocalClock(utcIso, { seconds: true })).toBe(expectedTime);
    expect(formatLocalClock(utcIso)).toBe(expectedTime.slice(0, 5));
    expect(formatLocalMonthDayTime(utcIso)).toContain(`${pad2(dt.getHours())}:${pad2(dt.getMinutes())}`);

    // Invalid or naive inputs fail closed to empty string without throwing RangeError.
    expect(formatLocalDateTime('2026-05-01T17:30:45')).toBe('');
    expect(formatLocalClock('not-a-date')).toBe('');
    expect(formatLocalMonthDayTime('not-a-date')).toBe('');
    expect(toDateTimeLocalInputValue(new Date('invalid'))).toBe('');
  });

  it('strictly parses datetime-local inputs as local civil wall time and rejects date-only or overflow values', () => {
    const localInput = '2026-05-02T01:15';
    const expected = new Date(2026, 4, 2, 1, 15, 0, 0).toISOString();
    expect(dateTimeLocalInputToIso(localInput)).toBe(expected);
    expect(dateTimeLocalInputToIso(localInput, { microsecondPrecision: true })).toBe(
      expected.replace('Z', '000Z'),
    );
    expect(toDateTimeLocalInputValue(expected)).toBe(localInput);

    // Date-only string must be rejected so JS cannot misparse it as UTC midnight.
    expect(dateTimeLocalInputToIso('2026-05-02')).toBeNull();
    // Calendar overflow must be rejected.
    expect(dateTimeLocalInputToIso('2026-02-31T10:00')).toBeNull();
    expect(dateTimeLocalInputToIso('2026-05-02T25:00')).toBeNull();
  });

  it('computes exact year totalDays (365 for common year, 366 for leap year)', () => {
    expect(computeChartWindow('year', new Date(2026, 5, 15)).totalDays).toBe(365);
    expect(computeChartWindow('year', new Date(2024, 5, 15)).totalDays).toBe(366);
  });
});
