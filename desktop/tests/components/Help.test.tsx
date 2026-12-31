import { StrictMode } from 'react';
import { QueryClientProvider } from '@tanstack/react-query';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { SettingsPage } from '@renderer/spaces/settings/SettingsPage';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { HelpButton, HelpProvider, HelpWelcome } from '@renderer/shared/help/Help';
import { helpCatalog, type HelpTopic } from '@renderer/shared/help/catalog';

vi.mock('@renderer/platform/settingsAdapter', () => ({ requestSettings: async () => ({}) }));
vi.mock('@renderer/spaces/settings/Providers', () => ({ Providers: () => null }));

const topics = helpCatalog(['one', 'two'].map((id, order) => JSON.stringify({
  id, title: id, category: '测试', order, text: '占位 ' + id,
  slots: order ? ['intro', 'setting:sync'] : ['intro', 'page:report.view'],
})));

function tree(items: HelpTopic[], ready = true, eligible = true) {
  return <StrictMode><HelpProvider topics={items}>
    <HelpWelcome ready={ready} eligible={eligible} />
    <HelpButton slot="intro" />
    <HelpButton slot="page:report.view" />
    <HelpButton slot="setting:sync" />
  </HelpProvider></StrictMode>;
}

beforeEach(() => {
  HTMLDialogElement.prototype.showModal = vi.fn(function (this: HTMLDialogElement) { this.open = true; });
  HTMLDialogElement.prototype.close = vi.fn(function (this: HTMLDialogElement) { this.open = false; });
});
afterEach(() => {
  cleanup();
  localStorage.clear();
  vi.unstubAllGlobals();
});

it('offers no empty controls, does not claim startup until ready and handles removed registrations', () => {
  const view = render(tree([]));
  expect(screen.queryByRole('button')).toBeNull();
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(localStorage.length).toBe(0);
  view.rerender(tree(topics, false));
  expect(screen.queryByRole('dialog')).toBeNull();
  view.rerender(tree(topics));
  expect(screen.getByRole('dialog')).toBeVisible();
  view.rerender(tree([]));
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(screen.queryByRole('button')).toBeNull();
});

it('never interrupts navigation or another modal and leaves the edition available for next launch', () => {
  const view = render(tree(topics, false));
  view.rerender(tree(topics, false, false));
  view.rerender(tree(topics));
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(localStorage.length).toBe(0);
  view.unmount();
  const priority = render(<><div aria-modal="true" role="alertdialog" />{tree(topics)}</>);
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(localStorage.length).toBe(0);
  priority.unmount();
  render(tree(topics));
  expect(screen.getByRole('dialog')).toBeVisible();
});

it('respects reduced motion and falls back to an accessible description on decode failure', () => {
  vi.stubGlobal('matchMedia', () => ({ matches: true }));
  const media = { kind: 'gif' as const, url: 'example.gif', alt: '动画描述' };
  render(tree(topics.map(topic => ({ ...topic, media }))));
  expect(screen.queryByRole('img')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: /播放示例/ }));
  fireEvent.error(screen.getByAltText('动画描述'));
  expect(screen.getByText('动画描述')).toBeVisible();
  expect(screen.getByText('占位 one')).toBeVisible();
});

it('opens replay on Enter from settings search without also activating the close button', () => {
  render(
    <QueryClientProvider client={createAppQueryClient()}>
      <HelpProvider topics={topics}>
        <SettingsPage params={{}} nav={{
          visitId: 'test', canGoBack: false, backLabel: null,
          pushTarget: vi.fn(), replaceTarget: vi.fn(), goBack: vi.fn(), selectSpace: vi.fn(),
        }} />
      </HelpProvider>
    </QueryClientProvider>,
  );
  const search = screen.getByPlaceholderText('搜索设置');
  fireEvent.change(search, { target: { value: '帮助' } });
  fireEvent.keyDown(search, { key: 'Enter', isComposing: true });
  expect(screen.queryByRole('dialog')).toBeNull();
  expect(fireEvent.keyDown(search, { key: 'Enter' })).toBe(false);
  expect(screen.getByRole('dialog', { name: '功能介绍' })).toBeVisible();
  expect(localStorage.length).toBe(0);
});

it('switches freely, handles close, replays despite opt-out, and limits local slots to their own content', () => {
  const first = render(tree(topics));
  const dialog = screen.getByRole('dialog');
  fireEvent.click(within(dialog).getByRole('button', { name: /two/ }));
  expect(within(dialog).getByText('占位 two')).toBeVisible();
  fireEvent.keyDown(dialog, { key: 'ArrowLeft' });
  expect(within(dialog).getByText('占位 one')).toBeVisible();
  fireEvent.click(screen.getByRole('checkbox'));
  fireEvent.click(screen.getByRole('button', { name: '关闭' }));
  first.unmount();
  render(tree(topics.map(topic => ({ ...topic, edition: 3 }))));
  expect(screen.queryByRole('dialog')).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: '功能介绍' }));
  expect(screen.getByRole('checkbox')).toBeChecked();
  fireEvent.click(screen.getByRole('button', { name: '完成' }));
  for (const [name, text] of [['本页帮助', '占位 one'], ['配置说明', '占位 two']] as const) {
    fireEvent.click(screen.getByRole('button', { name }));
    expect(screen.getByText(text)).toBeVisible();
    expect(screen.queryByRole('checkbox')).toBeNull();
    expect(screen.queryByRole('navigation')).toBeNull();
    fireEvent(screen.getByRole('dialog'), new Event('cancel'));
  }
});
