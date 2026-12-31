import { StrictMode } from 'react';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { HelpButton, HelpProvider, HelpWelcome } from '@renderer/shared/help/Help';
import { helpCatalog, type HelpTopic } from '@renderer/shared/help/catalog';

const topics = helpCatalog(['one', 'two'].map((id, order) => JSON.stringify({
  id, title: id, category: '测试', order, text: '占位 ' + id,
  slots: order ? ['intro', 'setting:sync'] : ['intro', 'page:report.view'],
})));

function tree(items: HelpTopic[], ready = true) {
  return <StrictMode><HelpProvider topics={items}>
    <HelpWelcome ready={ready} />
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
