import { shiftDay } from '@renderer/shared/calendar';

/** The records API uses a closed interval and stores microsecond timestamps. */
export function recordDateRange(startKey: string, endKey: string) {
  const start = new Date(startKey + 'T00:00:00');
  const next = new Date(shiftDay(endKey, 1) + 'T00:00:00');
  return {
    startTime: start.toISOString(),
    endTime: new Date(next.getTime() - 1).toISOString().replace(/Z$/, '999Z'),
  };
}

export function recordWindowOptions(today: string, days: 7 | 30 | 90) {
  return recordDateRange(shiftDay(today, 1 - days), today);
}
