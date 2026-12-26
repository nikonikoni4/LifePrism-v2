import { useEffect, useRef, useState } from 'react';

/**
 * Branded string types distinguishing absolute UTC ISO-8601 timestamps
 * from local civil calendar date keys (`YYYY-MM-DD`).
 */
export type UtcIsoString = string & { readonly __brand: 'UtcIsoString' };
export type LocalDateKey = string & { readonly __brand: 'LocalDateKey' };

/** Canonical 27-character microsecond UTC timestamp (`YYYY-MM-DDTHH:MM:SS.ffffffZ`). */
export const CANONICAL_UTC_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$/;

/** Timezone-aware ISO-8601 timestamp with `Z` or `±HH:MM` offset. */
export const OFFSET_ISO_RE =
  /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/;

/** Local `<input type="datetime-local">` value (`YYYY-MM-DDTHH:mm` with optional seconds). */
const DATETIME_LOCAL_RE =
  /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,3}))?)?$/;

function pad2(n: number): string {
  return String(n).padStart(2, '0');
}

function pad4(n: number): string {
  return String(n).padStart(4, '0');
}

function isValidIsoCalendarParts(raw: string): boolean {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/.exec(raw);
  if (!match) return false;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = Number(match[6]);
  if (hour > 23 || minute > 59 || second > 59) return false;
  const probe = new Date(Date.UTC(year, month - 1, day));
  return (
    probe.getUTCFullYear() === year &&
    probe.getUTCMonth() === month - 1 &&
    probe.getUTCDate() === day
  );
}

export function isCanonicalUtcIso(raw: string): raw is UtcIsoString {
  if (!CANONICAL_UTC_RE.test(raw) || !isValidIsoCalendarParts(raw)) return false;
  return !Number.isNaN(Date.parse(raw));
}

export function isValidLocalDateKey(raw: string | undefined): raw is LocalDateKey {
  if (!raw || !/^\d{4}-\d{2}-\d{2}$/.test(raw)) return false;
  const parts = raw.split('-').map(Number);
  const y = parts[0] ?? 0;
  const m = parts[1] ?? 0;
  const d = parts[2] ?? 0;
  const probe = new Date(y, m - 1, d);
  return probe.getFullYear() === y && probe.getMonth() === m - 1 && probe.getDate() === d;
}

/**
 * Strictly parse an ISO-8601 timestamp that explicitly carries a timezone offset (`Z` or `±HH:MM`).
 * Returns `null` for naive strings (like `2026-05-01` or `2026-05-01T12:00:00`) and invalid dates.
 */
export function parseUtcIso(raw: string): Date | null {
  const trimmed = raw.trim();
  if (!OFFSET_ISO_RE.test(trimmed) || !isValidIsoCalendarParts(trimmed)) return null;
  const dt = new Date(trimmed);
  return Number.isNaN(dt.getTime()) ? null : dt;
}

/** Format a local `Date` instance as `YYYY-MM-DD` using local calendar fields (never UTC). */
export function formatLocalDateKey(date: Date): LocalDateKey {
  const year = pad4(date.getFullYear());
  const month = pad2(date.getMonth() + 1);
  const day = pad2(date.getDate());
  return `${year}-${month}-${day}` as LocalDateKey;
}

// Within a constant UTC offset, clock coordinates and elapsed time advance together.
// Split at the transition so both occurrences of a repeated hour remain visible.
export function localClockPeriods(day: string) {
  const localDay = new Date(day + 'T00:00:00');
  const start = localDay.getTime();
  const end = localDay.setHours(24, 0, 0, 0);
  const midnight = Date.parse(day + 'T00:00:00Z');
  const originAt = (ms: number) => midnight + new Date(ms).getTimezoneOffset() * 60_000;
  const origin = originAt(start);
  const lastOrigin = originAt(end - 1);
  if (origin === lastOrigin) return [{ start, end, origin }];
  let left = start;
  let right = end - 1;
  while (right - left > 1) {
    const mid = Math.floor((left + right) / 2);
    if (originAt(mid) === origin) left = mid;
    else right = mid;
  }
  return [{ start, end: right, origin }, { start: right, end, origin: lastOrigin }];
}

export function getTodayLocalDateKey(now: Date = new Date()): LocalDateKey {
  return formatLocalDateKey(now);
}

/** Convert an explicit UTC/offset ISO-8601 string into its local calendar date key `YYYY-MM-DD`. */
export function isoToLocalDateKey(isoUtc: string): string {
  const dt = parseUtcIso(isoUtc);
  return dt ? formatLocalDateKey(dt) : '';
}

/** Format a UTC/offset ISO-8601 timestamp in the user's local timezone as `YYYY-MM-DD HH:MM[:SS]`. */
export function formatLocalDateTime(
  isoUtc: string,
  options?: { seconds?: boolean },
): string {
  const dt = parseUtcIso(isoUtc);
  if (!dt) return '';
  const datePart = formatLocalDateKey(dt);
  const hh = pad2(dt.getHours());
  const mm = pad2(dt.getMinutes());
  if (options?.seconds) {
    return `${datePart} ${hh}:${mm}:${pad2(dt.getSeconds())}`;
  }
  return `${datePart} ${hh}:${mm}`;
}

/** Format a UTC/offset ISO-8601 string, epoch ms, or `Date` as local `HH:MM` or `HH:MM:SS`. */
export function formatLocalClock(
  input: string | number | Date,
  options?: { seconds?: boolean },
): string {
  const dt =
    typeof input === 'string'
      ? parseUtcIso(input)
      : input instanceof Date
        ? input
        : new Date(input);
  if (!dt || Number.isNaN(dt.getTime())) return '';
  const hh = pad2(dt.getHours());
  const mm = pad2(dt.getMinutes());
  return options?.seconds ? `${hh}:${mm}:${pad2(dt.getSeconds())}` : `${hh}:${mm}`;
}

/**
 * Format a UTC/offset ISO-8601 timestamp as localized `M月D日 HH:MM` (e.g. chat messages).
 * Evaluates timezone dynamically so OS timezone changes take effect without restarting Electron.
 */
export function formatLocalMonthDayTime(isoUtc: string): string {
  const dt = parseUtcIso(isoUtc);
  if (!dt) return '';
  return new Intl.DateTimeFormat('zh-CN', {
    month: 'long',
    day: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    hour12: false,
  }).format(dt);
}

/** Format a local `Date` or UTC ISO string for `<input type="datetime-local">` (`YYYY-MM-DDTHH:mm`). */
export function toDateTimeLocalInputValue(input?: string | Date): string {
  let dt: Date;
  if (input === undefined) {
    dt = new Date();
  } else if (input instanceof Date) {
    if (Number.isNaN(input.getTime())) return '';
    dt = input;
  } else {
    const parsed = parseUtcIso(input);
    dt = parsed ?? new Date();
  }
  return `${formatLocalDateKey(dt)}T${pad2(dt.getHours())}:${pad2(dt.getMinutes())}`;
}

/**
 * Parse a `<input type="datetime-local">` value strictly as local civil wall time and convert to UTC ISO.
 * Rejects date-only strings (`YYYY-MM-DD`) and overflow dates (like `2026-02-31T10:00`).
 */
export function dateTimeLocalInputToIso(
  raw: string,
  options?: { microsecondPrecision?: boolean },
): string | null {
  const match = DATETIME_LOCAL_RE.exec(raw.trim());
  if (!match) return null;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = match[6] ? Number(match[6]) : 0;
  const ms = match[7] ? Number(match[7].padEnd(3, '0')) : 0;
  if (hour > 23 || minute > 59 || second > 59) return null;

  const dt = new Date(year, month - 1, day, hour, minute, second, ms);
  if (
    Number.isNaN(dt.getTime()) ||
    dt.getFullYear() !== year ||
    dt.getMonth() !== month - 1 ||
    dt.getDate() !== day ||
    dt.getHours() !== hour ||
    dt.getMinutes() !== minute ||
    dt.getSeconds() !== second
  ) {
    return null;
  }

  const iso = dt.toISOString();
  return options?.microsecondPrecision ? iso.replace(/Z$/, '000Z') : iso;
}

/**
 * Reactive local date key (`YYYY-MM-DD`) that automatically advances across local midnight
 * even when Electron stays resident in the system tray.
 */
export function useToday(): LocalDateKey {
  const [today, setToday] = useState<LocalDateKey>(() => getTodayLocalDateKey());
  useEffect(() => {
    const refresh = () => {
      const next = getTodayLocalDateKey();
      setToday((prev) => (prev === next ? prev : next));
    };
    const timer = window.setInterval(refresh, 30_000);
    const onVisible = () => {
      if (document.visibilityState === 'visible') refresh();
    };
    window.addEventListener('focus', refresh);
    window.addEventListener('pageshow', refresh);
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener('focus', refresh);
      window.removeEventListener('pageshow', refresh);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, []);
  return today;
}

/**
 * Track a user-selectable local date that defaults to `today` and automatically follows
 * midnight rollover ONLY while the user is still viewing the previous `today`.
 */
export function useFollowTodayDate(initial?: string): [string, (next: string) => void, LocalDateKey] {
  const today = useToday();
  const prevTodayRef = useRef<LocalDateKey>(today);
  const [date, setDate] = useState<string>(() => (initial && isValidLocalDateKey(initial) ? initial : today));

  useEffect(() => {
    const prevToday = prevTodayRef.current;
    if (prevToday !== today) {
      prevTodayRef.current = today;
      setDate((current) => (current === prevToday ? today : current));
    }
  }, [today]);

  return [date, setDate, today];
}
