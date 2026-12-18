import { useSyncExternalStore } from 'react';

export type DayPhase = 'dawn' | 'day' | 'dusk' | 'night';

function localPhase(): DayPhase {
  const hour = new Date().getHours();
  if (hour < 5 || hour >= 19) return 'night';
  if (hour < 8) return 'dawn';
  if (hour < 17) return 'day';
  return 'dusk';
}

// One clock per window. Recheck the wall clock at minute boundaries so clock and
// time zone changes are picked up even while the window stays in the foreground.
const listeners = new Set<() => void>();
let timer: number;

function tick() {
  window.clearTimeout(timer);
  timer = window.setTimeout(tick, 60_000 - Date.now() % 60_000);
  for (const notify of listeners) notify();
}

function subscribe(notify: () => void) {
  if (!listeners.size) {
    tick();
    window.addEventListener('focus', tick);
    window.addEventListener('pageshow', tick);
    document.addEventListener('visibilitychange', tick);
  }
  listeners.add(notify);
  return () => {
    listeners.delete(notify);
    if (listeners.size) return;
    window.clearTimeout(timer);
    window.removeEventListener('focus', tick);
    window.removeEventListener('pageshow', tick);
    document.removeEventListener('visibilitychange', tick);
  };
}

export function useDayPhase() {
  return useSyncExternalStore(subscribe, localPhase);
}
