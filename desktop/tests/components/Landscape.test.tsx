import { QueryClientProvider } from '@tanstack/react-query';
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it, vi } from 'vitest';
import { ChatFrame } from '@renderer/app/ChatFrame';
import { createAppQueryClient } from '@renderer/app/queryClient';
import HomePage from '@renderer/spaces/home/HomePage';

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

const local = (hour: number, minute = 0, second = 0) => new Date(2026, 11, 18, hour, minute, second);

function openChat(now: Date, systemDark: boolean) {
  vi.useFakeTimers();
  vi.setSystemTime(now);
  vi.stubGlobal('matchMedia', () => ({
    matches: systemDark, addEventListener: vi.fn(), removeEventListener: vi.fn(),
  }));
  const result = render(
    <QueryClientProvider client={createAppQueryClient()}>
      <ChatFrame chatInstance={0} entries={[]} activeSpace="home" onSelectSpace={vi.fn()}>
        <HomePage params={{}} nav={{
          visitId: 'home', canGoBack: false, backLabel: null, pushTarget: vi.fn(),
          replaceTarget: vi.fn(), selectSpace: vi.fn(), goBack: vi.fn(),
        }} />
      </ChatFrame>
    </QueryClientProvider>,
  );
  fireEvent.click(screen.getByLabelText('打开聊天侧栏'));
  return result;
}

function checkBoth(phase: string) {
  expect(screen.getByLabelText('首页')).toHaveAttribute('data-phase', phase);
  expect(screen.getByLabelText('与小屿聊天')).toHaveAttribute('data-phase', phase);
}

it('uses local daylight on a dark system, including a side-to-full switch and a tray restore', () => {
  openChat(local(12), true);
  checkBoth('day');
  const input = screen.getByLabelText('聊天内容');
  fireEvent.change(input, { target: { value: '还没写完' } });
  fireEvent.click(screen.getByLabelText('全屏聊天'));
  expect(document.querySelectorAll('.lp-sky canvas')).toHaveLength(2);
  checkBoth('day');
  vi.setSystemTime(local(18));
  fireEvent.focus(window);
  checkBoth('dusk');
  vi.setSystemTime(local(21));
  fireEvent(document, new Event('visibilitychange'));
  checkBoth('night');
  expect(input).toHaveValue('还没写完');
});

it.each([
  [5, 'night', 'dawn'],
  [8, 'dawn', 'day'],
  [17, 'day', 'dusk'],
  [19, 'dusk', 'night'],
  [24, 'night', 'night'],
] as const)('updates at local hour %i without a resize, even on a light system', (hour, before, after) => {
  const { unmount } = openChat(local(hour - 1, 59, 59), false);
  checkBoth(before);
  act(() => vi.advanceTimersByTime(1000));
  checkBoth(after);
  unmount();
  expect(vi.getTimerCount()).toBe(0);
});
