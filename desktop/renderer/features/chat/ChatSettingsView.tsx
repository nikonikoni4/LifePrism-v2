import { lazy, Suspense, useCallback, useEffect, useRef, useState } from 'react';
import { Bot, FileText, FolderOpen, RefreshCw } from 'lucide-react';
import type { ChatSettings } from '@bridge/chat';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { chatAdapter } from '@renderer/platform/chatAdapter';
import { shellAdapter } from '@renderer/platform/windowAdapter';
import { ExpandableText } from '@renderer/shared/ui/ExpandableText';
import { ChatAvatar } from './ChatLauncher';

const SafeMarkdown = lazy(() =>
  import('@renderer/shared/markdown/SafeMarkdown').then((module) => ({ default: module.SafeMarkdown })),
);

function describeError(error: unknown, fallback: string): string {
  const detail = error instanceof Error ? error.message.split('Error: ').at(-1) : null;
  return detail && /^[\u4e00-\u9fff]/u.test(detail) && detail.length < 100 ? detail : fallback;
}

const modules = { diary: '日记', mood: '心情', custom: '自定义记录', activity: '电脑活动', values: '价值与承诺' } as const;
type Source = keyof typeof modules;
type Access = ChatSettings['access'];

interface ChatSettingsViewProps {
  active: boolean;
  initialBotName: string;
  onBotNameSaved: (botName: string) => void;
  onDirtyChange: (dirty: boolean) => void;
}

export function ChatSettingsView({
  active,
  initialBotName,
  onBotNameSaved,
  onDirtyChange,
}: ChatSettingsViewProps) {
  const { state, connectionGen: generation, instanceId } = useBackendStatusStore((s) => s.status);
  const ready = state === 'ready' && !!instanceId;

  const [saved, setSaved] = useState<ChatSettings | null>(null);
  const [botName, setBotName] = useState(initialBotName);
  const [agentsMd, setAgentsMd] = useState('');
  const [access, setAccess] = useState<Access | null>(null);
  const [userEdited, setUserEdited] = useState(false);
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const requestRef = useRef(0);
  const dirtyRef = useRef(false);

  const effectiveBotName = saved === null && !userEdited ? initialBotName : botName;
  const dirty = saved !== null
    ? effectiveBotName !== saved.bot_name || agentsMd !== saved.agents_md ||
      (Object.keys(modules) as Source[]).some((key) => access?.[key] !== saved.access[key])
    : userEdited;
  dirtyRef.current = dirty;

  useEffect(() => {
    onDirtyChange(dirty);
  }, [dirty, onDirtyChange]);

  const loadSettings = useCallback(
    async (opts?: { force?: boolean; showReloadNotice?: boolean }) => {
      if (!ready || !instanceId) return;
      if (!opts?.force && dirtyRef.current) return;
      const ticket = ++requestRef.current;
      setLoading(true);
      setError('');
      try {
        const next = await chatAdapter.settings({
          kind: 'settings',
          generation,
          instance_id: instanceId,
        });
        if (ticket !== requestRef.current) return;
        setSaved(next);
        setBotName(next.bot_name);
        setAgentsMd(next.agents_md);
        setAccess(next.access);
        setUserEdited(false);
        onBotNameSaved(next.bot_name);
        if (opts?.showReloadNotice) {
          setNotice('已从 agent/AGENTS.md 重新读取');
        }
      } catch (err) {
        if (ticket === requestRef.current) {
          setError(describeError(err, '无法读取聊天设置，请稍后重试'));
        }
      } finally {
        if (ticket === requestRef.current) {
          setLoading(false);
        }
      }
    },
    [ready, instanceId, generation, onBotNameSaved],
  );

  useEffect(() => {
    if (!active) return;
    void loadSettings({ force: false });
  }, [active, loadSettings]);

  const trimmedName = effectiveBotName.trim();
  const displayName = trimmedName || saved?.bot_name || initialBotName || '小屿';
  const hasAgentsContent = agentsMd.trim().length > 0;

  async function handleSave() {
    if (!ready || !instanceId || saving || !trimmedName) return;
    setSaving(true);
    setError('');
    setNotice('');
    try {
      const next = await chatAdapter.saveSettings({
        kind: 'saveSettings',
        generation,
        instance_id: instanceId,
        bot_name: trimmedName,
        agents_md: agentsMd,
        ...(access && { access }),
      });
      setSaved(next);
      setBotName(next.bot_name);
      setAgentsMd(next.agents_md);
      setAccess(next.access);
      setUserEdited(false);
      onBotNameSaved(next.bot_name);
      setNotice('已保存，将在下一条消息生效');
    } catch (err) {
      setError(describeError(err, '保存聊天设置失败，请检查内容后重试'));
    } finally {
      setSaving(false);
    }
  }

  function handleRevert() {
    if (!saved) {
      setBotName(initialBotName);
      setAgentsMd('');
    } else {
      setBotName(saved.bot_name);
      setAgentsMd(saved.agents_md);
      setAccess(saved.access);
    }
    setUserEdited(false);
    setError('');
    setNotice('已放弃未保存更改');
  }

  async function handleOpenDir() {
    if (!ready || !instanceId) return;
    setError('');
    try {
      const res = await chatAdapter.openAgentDir({
        kind: 'openAgentDir',
        generation,
        instance_id: instanceId,
      });
      if (!res.opened) {
        setError(res.reason || '无法打开 agent 目录');
      }
    } catch (err) {
      setError(describeError(err, '无法打开 agent 目录'));
    }
  }

  return (
    <div className="chat-settings-pane" hidden={!active}>
      <div className="chat-scroll">
        <div className="cs-wrap">
          {error && (
            <p className="cs-alert" role="alert">
              {error}
            </p>
          )}

          <section className="cs-card" aria-label="机器人设定">
            <div className="cs-card-head">
              <h3 className="cs-card-title">
                <Bot size={16} />
                机器人设定
              </h3>
            </div>
            <div className="cs-identity-row">
              <ChatAvatar size={48} />
              <div className="cs-field">
                <label className="cs-label" htmlFor="chat-bot-name-input">
                  名称
                </label>
                <input
                  id="chat-bot-name-input"
                  className="cs-input"
                  type="text"
                  maxLength={24}
                  value={effectiveBotName}
                  placeholder="例如：小屿"
                  onChange={(event) => {
                    setBotName(event.target.value);
                    setUserEdited(true);
                    setNotice('');
                  }}
                />
              </div>
            </div>
          </section>

          {access && (
            <section className="cs-card" aria-label="记录访问权限">
              <div className="cs-card-head"><h3 className="cs-card-title">记录访问权限</h3></div>
              <p className="cs-access-hint">
                助手查询到的内容会发送给当前模型服务。关闭权限只影响之后的调用，已有对话仍会保留。
              </p>
              {(Object.keys(modules) as Source[]).map((key) => (
                <label key={key} className="cs-access-row">
                  <span>{modules[key]}</span>
                  <select
                    className="cs-input"
                    aria-label={modules[key] + '权限'}
                    disabled={saving || loading}
                    value={access[key]}
                    onChange={(event) => {
                      setAccess({ ...access, [key]: event.target.value });
                      setNotice('');
                    }}
                  >
                    <option value="off">关闭</option>
                    <option value="read">只读</option>
                    {key !== 'activity' && key !== 'values' && (
                      <>
                        <option value="confirm">写入前确认</option>
                        <option value="direct">直接写入</option>
                      </>
                    )}
                  </select>
                </label>
              ))}
            </section>
          )}

          <section className="cs-card" aria-label="自定义提示词">
            <div className="cs-card-head">
              <h3 className="cs-card-title">
                <FileText size={16} />
                自定义提示词
              </h3>
              <span className={'cs-pill ' + (hasAgentsContent ? 'ok' : 'warn')}>
                {hasAgentsContent ? '已启用' : '为空'}
              </span>
            </div>

            <div className="cs-file-bar">
              <span className="cs-path" title={saved?.agent_dir ?? 'agent/AGENTS.md'}>
                agent/AGENTS.md
              </span>
              <div className="cs-file-actions">
                <button
                  type="button"
                  className="cs-mini-btn"
                  disabled={!ready}
                  onClick={() => void handleOpenDir()}
                >
                  <FolderOpen size={13} />
                  打开目录
                </button>
                <button
                  type="button"
                  className="cs-mini-btn"
                  disabled={!ready || loading || saving}
                  onClick={() => void loadSettings({ force: true, showReloadNotice: true })}
                >
                  <RefreshCw size={13} />
                  {loading ? '读取中…' : '重新读取'}
                </button>
              </div>
            </div>

            <div className="cs-expandable">
              <ExpandableText
                title={displayName}
                label="AGENTS.md"
                value={agentsMd}
                onChange={(next) => {
                  setAgentsMd(next);
                  setUserEdited(true);
                  setNotice('');
                }}
                className="cs-textarea"
                rows={9}
                maxLength={32768}
                placeholder="写下长期背景、沟通偏好、约定规则… 支持 Markdown"
                backLabel="返回聊天设置"
                saveHint="返回后请点击保存设置"
                renderMarkdown={(text) => (
                  <Suspense fallback={<p className="whitespace-pre-wrap">{text}</p>}>
                    <SafeMarkdown
                      content={text}
                      className="chat-prose"
                      onOpenLink={(url) => void shellAdapter.openExternalSafe(url)}
                    />
                  </Suspense>
                )}
              />
            </div>
          </section>
        </div>
      </div>

      <footer className="cs-footer">
        <div className="cs-footer-status" role="status">
          {!ready
            ? '本地服务未连接，修改已保留在当前界面'
            : saving
              ? '正在保存…'
              : dirty
                ? '有未保存的更改（保存后在下一条消息生效）'
                : notice || (loading ? '正在读取设置…' : '已保存')}
        </div>
        <div className="cs-footer-actions">
          <button
            type="button"
            className="cs-btn-secondary"
            disabled={!dirty || saving}
            onClick={handleRevert}
          >
            放弃更改
          </button>
          <button
            type="button"
            className="cs-btn-primary"
            disabled={!ready || !dirty || !trimmedName || saving}
            onClick={() => void handleSave()}
          >
            {saving ? '保存中…' : '保存设置'}
          </button>
        </div>
      </footer>
    </div>
  );
}
