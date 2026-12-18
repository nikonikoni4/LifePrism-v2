import { QueryClientProvider } from '@tanstack/react-query';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it, vi, beforeEach } from 'vitest';
import type { ChatBridge, Turn } from '@bridge/chat';
import { chatAdapter } from '@renderer/platform/chatAdapter';
import { ChatFrame } from '@renderer/app/ChatFrame';
import { DEFAULT_DOCK_ENTRIES } from '@renderer/app/catalog';
import { createAppQueryClient } from '@renderer/app/queryClient';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';
// Transform the lazy Markdown dependency before timing user interactions in jsdom.
import '@renderer/shared/markdown/SafeMarkdown';

const originalStatus = useBackendStatusStore.getState().status;
const snapshot = vi.fn();
const moods = vi.fn();
const day = vi.fn();

vi.mock('@renderer/platform/chatAdapter', () => ({
  chatAdapter: { history: vi.fn(), send: vi.fn(), stop: vi.fn() },
}));

beforeEach(() => {
  useBackendStatusStore.getState().setStatus({ ...originalStatus, state: 'ready', instanceId: 'test' });
  const turns: Turn[] = [];
  vi.mocked(chatAdapter.history).mockImplementation(async () => ({
    turns: [...turns], has_more: false, instance_id: 'test', revision: 1,
    target: { address: 'https://demo.invalid/v1', model: 'demo', name: '服务商' },
  }));
  const send: ChatBridge['send'] = async (cmd, notify) => {
    const turn: Turn = {
      run_id: cmd.run_id, seq: 1, created_at: new Date().toISOString(), question: cmd.question,
      answer: '', reference: cmd.reference, state: 'running', error: '',
    };
    notify({ started: turn });
    notify({ delta: '回复' });
    const result: Turn = { ...turn, state: 'completed', answer: '回复' };
    turns.push(result);
    return result;
  };
  vi.mocked(chatAdapter.send).mockImplementation(send);
});

vi.mock('@renderer/features/diary', async (load) => ({
  ...await load<typeof import('@renderer/features/diary')>(),
  useDiarySnapshot: (date: string) => snapshot(date),
}));
vi.mock('@renderer/features/mood', async (load) => ({
  ...await load<typeof import('@renderer/features/mood')>(),
  useMoodEntries: () => moods(),
}));
vi.mock('@renderer/features/activity', async (load) => ({
  ...await load<typeof import('@renderer/features/activity')>(),
  useDay: () => day(),
}));

function mount(width = 1400) {
  vi.stubGlobal('innerWidth', width);
  const select = vi.fn();
  const client = createAppQueryClient();
  const tree = (instance: number, title: string) => (
    <QueryClientProvider client={client}>
      <ChatFrame
        chatInstance={instance}
        entries={DEFAULT_DOCK_ENTRIES}
        activeSpace="home"
        onSelectSpace={select}
      >
        <textarea aria-label={title} />
      </ChatFrame>
    </QueryClientProvider>
  );
  const { rerender } = render(tree(0, '日记正文'));
  return { select, changePage: () => rerender(tree(0, '心情')), changeData: () => rerender(tree(1, '日记正文')) };
}

const click = (name: string) => fireEvent.click(screen.getByRole('button', { name }));
const input = () => screen.getByLabelText('聊天内容');
const type = (value: string) => fireEvent.change(input(), { target: { value } });
const escape = () => fireEvent.keyDown(input(), { key: 'Escape' });

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  vi.clearAllMocks();
  useBackendStatusStore.getState().setStatus(originalStatus);
});

describe('Window-wide chat', () => {
  it('shares one draft across both entry points and page changes without pushing a navigation visit', () => {
    const { select, changePage } = mount();
    const diary = screen.getByLabelText('日记正文');
    fireEvent.change(diary, { target: { value: '日记未完成' } });
    click('打开聊天侧栏');
    expect(input()).toHaveFocus();
    type('聊到一半');
    click('全屏聊天');
    expect(screen.getByRole('dialog')).toContainElement(input());
    expect(diary.closest('[inert]')).not.toBeNull();
    fireEvent.keyDown(document.body, { key: 'Escape' });
    expect(screen.getByRole('complementary')).toContainElement(input());
    expect(screen.getByLabelText('日记正文')).toBe(diary);
    expect(diary).toHaveValue('日记未完成');
    click('收起聊天');
    click('打开全屏聊天');
    expect(input()).toHaveValue('聊到一半');
    click('切换到聊天侧栏');
    changePage();
    expect(input()).toHaveValue('聊到一半');
    expect(select).not.toHaveBeenCalled();
    click('收起聊天');
    click('打开全屏聊天');
    escape();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.queryByRole('complementary')).toBeNull();
  });

  it('uses a dismissible overlay when narrow, respects modal editors and restores focus', () => {
    mount(780);
    const editor = screen.getByLabelText('日记正文');
    editor.focus();
    const shortcut = () => fireEvent.keyDown(window, { key: 'j', ctrlKey: true });
    const modal = document.createElement('dialog');
    modal.open = true;
    document.body.append(modal);
    shortcut();
    expect(screen.queryByRole('complementary')).toBeNull();
    expect(screen.queryByRole('dialog', { name: '与小屿聊天' })).toBeNull();
    modal.remove();
    shortcut();
    expect(screen.getByRole('dialog')).toHaveAttribute('aria-modal', 'true');
    expect(editor.closest('[inert]')).not.toBeNull();
    vi.stubGlobal('innerWidth', 1376);
    fireEvent.resize(window);
    expect(screen.getByRole('complementary')).toBeVisible();
    expect(editor.closest('[inert]')).toBeNull();
    shortcut();
    expect(editor).toHaveFocus();
  });

  it('keeps IME and multiline drafts private, separates examples and clears state on instance change', async () => {
    const { changeData } = mount();
    click('打开聊天侧栏');
    type('**草稿**');
    fireEvent.keyDown(input(), { key: 'Enter', isComposing: true });
    fireEvent.keyDown(input(), { key: 'Enter', shiftKey: true });
    expect(input()).toHaveValue('**草稿**');
    click('查看示例对话');
    expect(screen.getByText('查看 2 条相关记录')).toBeVisible();
    click('退出示例');
    expect(input()).toHaveValue('**草稿**');
    await screen.findByText('服务商 · demo');
    fireEvent.keyDown(input(), { key: 'Enter' });
    expect(chatAdapter.send).not.toHaveBeenCalled();
    expect(screen.getByText('https://demo.invalid/v1')).toBeVisible();
    click('确认发送');
    const log = screen.getByRole('log');
    expect((await within(log).findByText('草稿', {}, { timeout: 4000 })).tagName).toBe('STRONG');
    click('查看示例对话');
    expect(screen.queryByRole('log')).toBeNull();
    click('退出示例');
    expect(input()).toHaveValue('');
    type('新草稿');
    click('收起聊天');
    click('打开聊天侧栏');
    expect(input()).toHaveValue('新草稿');
    expect(screen.getByRole('log')).toHaveTextContent('草稿');
    changeData();
    expect(input()).toHaveValue('');
    expect(screen.queryByRole('log')).toBeNull();
    await screen.findByText('服务商 · demo');
  });

  it('reads records only on request, supports removing a reference and keeps only its summary', async () => {
    useBackendStatusStore.getState().setStatus({ ...originalStatus, state: 'ready', instanceId: 'test' });
    snapshot.mockReturnValue({ data: { state: 'active', entry: { content_md: '# 日期标题\n私人正文' } } });
    moods.mockReturnValue({ data: [] });
    day.mockReturnValue({ data: [] });
    mount();
    click('打开聊天侧栏');
    click('查看示例对话');
    click('退出示例');
    expect(snapshot).not.toHaveBeenCalled();
    expect(moods).not.toHaveBeenCalled();
    expect(day).not.toHaveBeenCalled();
    click('引用记录');
    expect(snapshot).toHaveBeenCalledWith(getTodayLocalDateKey());
    escape();
    expect(screen.queryByRole('group', { name: '引用今日记录' })).toBeNull();
    click('引用记录');
    fireEvent.click(screen.getByText('日期标题'));
    click('移除引用');
    click('引用记录');
    fireEvent.click(screen.getByText('日期标题'));
    type('回顾');
    await screen.findByText('服务商 · demo');
    click('发送消息');
    click('确认发送');
    await screen.findByText('回复');
    expect(vi.mocked(chatAdapter.send).mock.calls[0]![0].reference).not.toContain('私人正文');
    expect(screen.getByRole('log')).toHaveTextContent('日期标题');
    expect(screen.getByRole('log')).not.toHaveTextContent('私人正文');
  });

  it('preserves unsent text when no model or service is available', () => {
    useBackendStatusStore.getState().setStatus(originalStatus);
    mount();
    click('打开聊天侧栏');
    type('未发送');
    fireEvent.keyDown(input(), { key: 'Enter' });
    expect(input()).toHaveValue('未发送');
    expect(screen.getByRole('button', { name: '发送消息' })).toBeDisabled();
    expect(chatAdapter.send).not.toHaveBeenCalled();
  });
});
