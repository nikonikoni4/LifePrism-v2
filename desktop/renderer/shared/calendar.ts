import { formatLocalDateKey } from './time';
import type { Period } from './widgets';

export const localDay = (date: string) => new Date(date + 'T00:00:00');
export function shiftDay(date: string, amount: number): string {
  const d = localDay(date);
  d.setDate(d.getDate() + amount);
  return formatLocalDateKey(d);
}
export function shiftPeriod(period: Period, date: string, by: number) {
  if (period !== 'monthly') return shiftDay(date, by * (period === 'weekly' ? 7 : 1));
  const d = localDay(date),
    n = d.getDate();
  d.setDate(1);
  d.setMonth(d.getMonth() + by);
  const last = new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate();
  d.setDate(Math.min(n, last));
  return formatLocalDateKey(d);
}
export const weekday = (date: string) => (localDay(date).getDay() + 6) % 7;
export function periodDays(period: Period, date: string) {
  if (period === 'daily') return [date];
  const d = localDay(date);
  const start = period === 'monthly' ? date.slice(0, 8) + '01' : shiftDay(date, -weekday(date));
  const length = period === 'monthly' ? new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate() : 7;
  return Array.from({ length }, (_, i) => shiftDay(start, i));
}
export const shortDate = (date: string) => Number(date.slice(5, 7)) + '月' + Number(date.slice(-2)) + '日';
export const weekLabel = (date: string) => '周' + '一二三四五六日'[weekday(date)];
export function rangeLabel(period: Period, date: string) {
  const days = periodDays(period, date);
  const start = days[0]!,
    end = days.at(-1)!;
  if (period === 'monthly') return start.slice(0, 4) + '年' + Number(start.slice(5, 7)) + '月';
  const prefix = start.slice(0, 4) + '年' + shortDate(start);
  if (period === 'daily') return prefix + ' · ' + weekLabel(start);
  return (
    prefix +
    ' – ' +
    (start.slice(0, 4) !== end.slice(0, 4) ? end.slice(0, 4) + '年' : '') +
    (start.slice(0, 7) === end.slice(0, 7) ? Number(end.slice(8)) + '日' : shortDate(end))
  );
}
