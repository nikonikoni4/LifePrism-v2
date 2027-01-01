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
  chatAdapter: {
    history: vi.fn(),
    send: vi.fn(),
    stop: vi.fn(),
    settings: vi.fn(),
    saveSettings: vi.fn(),
    decision: vi.fn(),
    openAgentDir: vi.fn(),
  },
}));

beforeEach(() => {
  useBackendStatusStore.getState().setStatus({ ...originalStatus, state: 'ready', instanceId: 'test' });
  const turns: Turn[] = [];
  let savedSettings: Awaited<ReturnType<ChatBridge['settings']>> = {
    access: { diary: 'direct', mood: 'direct', custom: 'direct', activity: 'read', values: 'read' },
    instance_id: 'test',
    bot_name: '小屿',
    agents_md: '# 初始偏好\n回复精炼',
    agent_dir: 'D:/mock/agent',
  };
  vi.mocked(chatAdapter.history).mockImplementation(async () => ({
    turns: [...turns], has_more: false, instance_id: 'test', revision: 1, session_generation: 0,
    bot_name: savedSettings.bot_name,
    target: { address: 'https://demo.invalid/v1', model: 'demo', name: '服务商' },
  }));
  vi.mocked(chatAdapter.settings).mockImplementation(async () => ({ ...savedSettings }));
  vi.mocked(chatAdapter.saveSettings).mockImplementation(async (cmd) => {
    savedSettings = {
      ...savedSettings,
      bot_name: cmd.bot_name,
      agents_md: cmd.agents_md,
      access: cmd.access ?? savedSettings.access,
    };
    return { ...savedSettings };
  });
  vi.mocked(chatAdapter.openAgentDir).mockResolvedValue({ opened: true });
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
  const visit = vi.fn(() => true);
  const client = createAppQueryClient();
  const tree = (instance: number, title: string) => (
    <QueryClientProvider client={client}>
      <ChatFrame
        chatInstance={instance}
        entries={DEFAULT_DOCK_ENTRIES}
        activeSpace="home"
        onSelectSpace={select}
        onVisit={visit}
      >
        <textarea aria-label={title} />
      </ChatFrame>
    </QueryClientProvider>
  );
  const { rerender } = render(tree(0, '日记正文'));
  return { visit, select, changePage: () => rerender(tree(0, '心情')), changeData: () => rerender(tree(1, '日记正文')) };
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
  it('keeps ordered photo drafts per session through preview, paste, removal and a single send', async ({ onTestFinished }) => {
    // jsdom has no top layer. The browser's showModal sets open synchronously.
    if (!HTMLDialogElement.prototype.showModal) {
      Object.defineProperty(HTMLDialogElement.prototype, 'showModal', {
        configurable: true, value(this: HTMLDialogElement) { this.open = true; },
      });
      onTestFinished(() => { Reflect.deleteProperty(HTMLDialogElement.prototype, 'showModal'); });
    }
    const sid = '221bad3d-dacf-41d7-a00e-4cb62f4faf87';
    vi.mocked(chatAdapter.history).mockImplementation(async () => ({
      instance_id: 'test', revision: 1, bot_name: '小屿', session_generation: 1, turns: [], has_more: false,
      sessions: { [sid]: '手机对话' }, target: { name: '服务商', model: 'demo', address: 'https://demo.invalid' },
    }));
    const close = vi.fn();
    vi.stubGlobal('createImageBitmap', async () => ({ width: 640, height: 480, close }));
    let encoded = 0;
    vi.stubGlobal('OffscreenCanvas', class {
      getContext() { return { drawImage: vi.fn(), fillRect: vi.fn() }; }
      async convertToBlob() { return new Blob([String(++encoded)], { type: 'image/jpeg' }); }
    });
    mount();
    click('打开全屏聊天');
    await screen.findByLabelText('会话记录');
    type('看一下');
    const file = new File(['sample'], 'test.png', { type: 'image/png' });
    fireEvent.change(screen.getByLabelText('选择聊天图片'), { target: { files: [file, file] } });
    await screen.findByLabelText('移除图片 2');
    expect(input()).toHaveValue('看一下');
    click('预览图片 1');
    click('下一张');
    expect(screen.getByText('2 / 2')).toBeVisible();
    click('移除');
    fireEvent.paste(input(), { clipboardData: { files: [file], getData: () => '' } });
    await screen.findByLabelText('移除图片 2');
    expect(close).toHaveBeenCalledTimes(3);
    fireEvent.change(screen.getByLabelText('会话记录'), { target: { value: sid } });
    await screen.findByText(/手机对话/);
    expect(screen.queryByLabelText('移除图片 1')).toBeNull();
    expect(input()).toHaveValue('');
    fireEvent.change(screen.getByLabelText('会话记录'), { target: { value: 'default' } });
    await screen.findByText(/手机对话/);
    expect(input()).toHaveValue('看一下');
    type('看一下这两张');
    expect(chatAdapter.send).not.toHaveBeenCalled();
    click('发送消息');
    expect(chatAdapter.send).toHaveBeenCalledTimes(1);
    expect(vi.mocked(chatAdapter.send).mock.calls[0]![0]).toMatchObject({
      session_id: 'default', images: [btoa('1'), btoa('3')], question: '看一下这两张',
    });
    await screen.findByText('回复');
    expect(screen.queryByLabelText('移除图片 1')).toBeNull();
  });

  it('restores the photo and text when the provider rejects the image after acknowledgement', async () => {
    vi.stubGlobal('createImageBitmap', async () => ({ width: 400, height: 400, close() {} }));
    vi.stubGlobal('OffscreenCanvas', class {
      getContext() { return { drawImage: vi.fn(), fillRect: vi.fn() }; }
      async convertToBlob() { return new Blob(['photo'], { type: 'image/jpeg' }); }
    });
    vi.mocked(chatAdapter.send).mockImplementationOnce(async (cmd, notify) => {
      const turn: Turn = { seq: 1, run_id: cmd.run_id, state: 'running', question: cmd.question,
        created_at: new Date().toISOString(), answer: '', reference: null, error: '' };
      notify({ started: turn });
      return { ...turn, state: 'failed', error: '模型未接受图文请求' };
    });
    mount();
    click('打开全屏聊天');
    type('图片里有什么');
    fireEvent.drop(input(), { dataTransfer: { files: [new File(['x'], 'x.png', { type: 'image/png' })] } });
    await screen.findByLabelText('移除图片 1');
    click('发送消息');
    await screen.findByText('模型未接受图文请求');
    expect(input()).toHaveValue('图片里有什么');
    expect(screen.getByLabelText('移除图片 1')).toBeVisible();
  });

  it('shows record links and submits approval through the UI only', async () => {
    const turn: Turn = {
      seq: 1, run_id: 'r1', created_at: new Date().toISOString(), question: '测试',
      reference: null, answer: '等待确认', error: '', state: 'completed',
      actions: [
        { id: 'a', name: 'search_records', status: 'read', preview: '', targets: [
          { source: 'diary', key: '2026-12-17', label: '日记', day: '2026-12-17', type_id: '' },
        ] },
        { id: 'b', name: 'write_mood', status: 'pending', preview: '分数  82', targets: [] },
      ],
    };
    vi.mocked(chatAdapter.history).mockResolvedValue({
      instance_id: 'test', revision: 1, bot_name: '小屿', target: null,
      session_generation: 1, has_more: false, turns: [turn],
    });
    vi.mocked(chatAdapter.decision).mockResolvedValue({
      ...turn, actions: [turn.actions![0]!, { ...turn.actions![1]!, status: 'saved', preview: '' }],
    });
    const { visit } = mount();
    click('打开全屏聊天');
    expect(await screen.findByText('分数 82')).toBeVisible();
    click('确认保存');
    expect(await screen.findByText('已保存 · 写入心情')).toBeVisible();
    expect(chatAdapter.decision).toHaveBeenCalledWith(expect.objectContaining({ action_id: 'b', run_id: 'r1', approve: true }));
    expect(chatAdapter.send).not.toHaveBeenCalled();
    fireEvent.click(screen.getByText('查看相关记录 · 1 次查询'));
    click('日记 2026-12-17');
    expect(visit).toHaveBeenCalledWith({ targetId: 'diary.day', params: { date: '2026-12-17', initialMode: 'read' } });
  });

  it('saves independent module permissions and keeps values read only', async () => {
    mount();
    click('打开全屏聊天');
    click('聊天设置');
    const permission = await screen.findByLabelText('心情权限');
    expect(permission).toHaveValue('direct');
    expect(within(screen.getByLabelText('价值与承诺权限')).getAllByRole('option')).toHaveLength(2);
    fireEvent.change(permission, { target: { value: 'confirm' } });
    click('保存设置');
    await screen.findByText('已保存，将在下一条消息生效');
    expect(chatAdapter.saveSettings).toHaveBeenCalledWith(expect.objectContaining({
      access: { diary: 'direct', mood: 'confirm', custom: 'direct', activity: 'read', values: 'read' },
    }));
  });

  it('drops cached turns when a synced conversation replaces this branch', async () => {
    let version = 1;
    vi.mocked(chatAdapter.history).mockImplementation(async () => ({
      instance_id: 'test', revision: 1, bot_name: '小屿', target: null,
      session_generation: version, has_more: true,
      turns: [{
        seq: version, run_id: 'r' + version, created_at: new Date().toISOString(),
        question: version === 1 ? '旧分支' : '新分支', answer: '完成',
        reference: null, state: 'completed' as const, error: '',
      }],
    }));
    mount();
    click('打开全屏聊天');
    await screen.findByText('旧分支');
    version = 2;
    fireEvent(window, new Event('lifeprism-models-saved'));
    await screen.findByText('新分支');
    expect(screen.queryByText('旧分支')).toBeNull();
  });

  it('offers model setup from an unsent chat and keeps the draft', async () => {
    vi.mocked(chatAdapter.history).mockResolvedValue({
      turns: [], has_more: false, instance_id: 'test', revision: 1,
      session_generation: 0, bot_name: '小屿', target: null,
    });
    const { visit } = mount(720);
    click('打开全屏聊天');
    type('待发送的消息');
    expect(screen.getByRole('button', { name: '发送消息' })).toBeDisabled();
    fireEvent.click(await screen.findByRole('button', { name: '设置默认模型' }));
    expect(visit).toHaveBeenCalledWith({ targetId: 'settings.home', params: { tab: 'providers' } });
    click('打开全屏聊天');
    expect(input()).toHaveValue('待发送的消息');
  });

  it('keeps the Dock inside full chat and leaves only after successful navigation', async () => {
    const { select } = mount();
    click('打开全屏聊天');
    type('先留着');
    const dock = screen.getByTestId('module-dock');
    expect(dock.closest('[inert]')).toBeNull();
    expect(screen.getByRole('dialog')).toContainElement(dock);
    expect(screen.getByTestId('dock-item-chat')).toHaveAttribute('aria-current', 'page');
    expect(dock).toHaveClass('pointer-events-none');
    fireEvent.focus(screen.getByRole('button', { name: '展开顶部导航 Dock' }));
    expect(dock).toHaveClass('pointer-events-auto');
    select.mockReturnValueOnce(false);
    fireEvent.click(screen.getByTestId('dock-item-settings'));
    expect(select).toHaveBeenCalledWith('settings');
    expect(screen.getByRole('dialog')).toBeVisible();
    select.mockReturnValueOnce(true);
    fireEvent.click(screen.getByTestId('dock-item-settings'));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.getAllByTestId('module-dock')).toHaveLength(1);
    click('打开聊天侧栏');
    expect(input()).toHaveValue('先留着');
    await screen.findByText('服务商 · demo');
  });

  it('shares one draft across both entry points and page changes without pushing a navigation visit', () => {
    const { select, changePage } = mount();
    const dock = screen.getByTestId('module-dock');
    expect(dock).toHaveClass('pointer-events-none');
    expect(dock).not.toContainElement(screen.getByLabelText('打开聊天侧栏'));
    expect(screen.getByLabelText('打开聊天侧栏')).toHaveClass('chat-launcher');
    expect(screen.getByLabelText('打开聊天侧栏')).toHaveAttribute('aria-keyshortcuts', 'Control+J');
    const diary = screen.getByLabelText('日记正文');
    const page = diary.closest('[data-chat-launcher]');
    expect(page).toHaveAttribute('data-chat-launcher', 'visible');
    fireEvent.change(diary, { target: { value: '日记未完成' } });
    click('打开聊天侧栏');
    expect(page).not.toHaveAttribute('data-chat-launcher');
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
    expect(page).toHaveAttribute('data-chat-launcher', 'visible');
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
    expect(screen.getByTestId('module-dock').closest('[inert]')).not.toBeNull();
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
    expect(screen.queryByRole('group', { name: '确认发送范围' })).toBeNull();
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

  it('supports left-sidebar chat settings, shared ExpandableText editing, bot name sync, and Escape return', async () => {
    mount();
    click('打开全屏聊天');
    await screen.findByText('服务商 · demo', { selector: '#chat-hint' });
    type('保留的草稿');

    const sidebar = screen.getByLabelText('聊天左侧导航');
    expect(sidebar).toHaveAttribute('data-collapsed', 'false');
    click('折叠左侧栏');
    expect(sidebar).toHaveAttribute('data-collapsed', 'true');
    click('展开左侧栏');
    expect(sidebar).toHaveAttribute('data-collapsed', 'false');

    fireEvent.click(within(sidebar).getByRole('button', { name: '聊天设置' }));
    const nameInput = await screen.findByLabelText('名称');
    const agentsInput = screen.getByLabelText('AGENTS.md');
    expect(nameInput).toHaveValue('小屿');
    expect(agentsInput).toHaveValue('# 初始偏好\n回复精炼');
    expect(screen.queryByText(/System Prompt/i)).toBeNull();

    // Open shared ExpandableText modal to edit AGENTS.md
    fireEvent.click(screen.getByRole('button', { name: '展开编辑AGENTS.md' }));
    const expandedEditor = screen.getByLabelText('编辑AGENTS.md');
    expect(expandedEditor).toHaveValue('# 初始偏好\n回复精炼');
    fireEvent.change(expandedEditor, { target: { value: '# 新偏好\n先给结论' } });
    fireEvent.click(screen.getByRole('button', { name: '完成编辑' }));
    expect(agentsInput).toHaveValue('# 新偏好\n先给结论');

    fireEvent.change(nameInput, { target: { value: '阿默' } });
    expect(within(sidebar).getByLabelText('有未保存更改')).toBeVisible();

    fireEvent.click(screen.getByRole('button', { name: '保存设置' }));
    await screen.findByText('已保存，将在下一条消息生效');
    expect(chatAdapter.saveSettings).toHaveBeenCalledWith({
      kind: 'saveSettings',
      generation: 0,
      instance_id: 'test',
      bot_name: '阿默',
      agents_md: '# 新偏好\n先给结论',
      access: { diary: 'direct', mood: 'direct', custom: 'direct', activity: 'read', values: 'read' },
    });

    // Open agent directory button
    fireEvent.click(screen.getByRole('button', { name: '打开目录' }));
    expect(chatAdapter.openAgentDir).toHaveBeenCalledTimes(1);

    // Escape from settings returns to chat without losing draft and reflects new bot name
    fireEvent.keyDown(nameInput, { key: 'Escape' });
    expect(input()).toHaveValue('保留的草稿');
    expect(input()).toHaveAttribute('placeholder', '和阿默聊聊…');
    expect(screen.getByRole('dialog', { name: '与阿默聊天' })).toBeVisible();

    // Side view also exposes settings toggle on the left of chat header
    click('切换到聊天侧栏');
    expect(screen.queryByLabelText('聊天左侧导航')).toBeNull();
    click('聊天设置');
    await screen.findByDisplayValue('阿默');
    click('返回对话');
    expect(input()).toHaveValue('保留的草稿');
  });
});
