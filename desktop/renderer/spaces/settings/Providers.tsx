import { useState, useEffect } from 'react';
import {
  Boxes,
  Cable,
  Check,
  ChevronDown,
  CircleCheck,
  Download,
  Eye,
  EyeOff,
  Plus,
  Server,
  ShieldCheck,
  SlidersHorizontal,
  Trash2,
  X,
} from 'lucide-react';
import type { Binding, Configuration, Model, ModelSnapshot, Provider } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { registerQuitFlushHandler } from '@renderer/platform/quitFlushRegistry';
import { Panel, Modal, Load, message, useSettings } from './parts';

const deepSeek = 'https://api.deepseek.com';
const deepSeekAnthropic = deepSeek + '/anthropic';
const presets = [
  ['DeepSeek', deepSeek, 'openai', 'deepseek-flash', 'deepseek-v4-pro'],
  ['OpenAI', 'https://api.openai.com/v1', 'openai', 'gpt-4o-mini', 'gpt-4o'],
  ['Ollama', 'http://localhost:11434/v1', 'custom'],
  ['Anthropic', 'https://api.anthropic.com/v1', 'anthropic', 'claude-sonnet-4-5'],
  ['自定义服务', '', 'custom'],
] as const;
export function Brand({ name }: { name: string }) {
  return presets.some(([label]) => name === label && label !== '自定义服务') ? (
    <span className="brand-icon" data-provider={name} aria-hidden="true" />
  ) : (
    <Server />
  );
}

const model = (name: string): Model => ({ name, temperature: null, max_tokens: 1024 });
function preset(i: number): Provider {
  const [name, base_url, adapter, ...names] = presets[i]!;
  return {
    name,
    id: crypto.randomUUID(),
    adapter,
    base_url,
    models: names.map(model),
    timeout: 30,
    retries: 1,
  };
}

function refKey(ref: Binding | null) {
  return ref ? JSON.stringify([ref.provider_id, ref.model]) : '';
}
function Assignment({
  value,
  config,
  onChange,
  label,
  empty,
}: {
  value: Binding | null;
  config: Configuration;
  onChange: (ref: Binding | null) => void;
  label: string;
  empty: string;
}) {
  const items = config.providers.flatMap((p) =>
    p.models.map((m) => ({
      ref: { provider_id: p.id, model: m.name },
      name: p.name + ' · ' + m.name,
    })),
  );
  return (
    <select
      aria-label={label}
      value={refKey(value)}
      onChange={(e) => onChange(items.find((i) => refKey(i.ref) === e.target.value)?.ref ?? null)}
    >
      <option value="">{empty}</option>
      {items.map((i) => (
        <option key={refKey(i.ref)} value={refKey(i.ref)}>
          {i.name}
        </option>
      ))}
    </select>
  );
}

export function Providers() {
  const query = useSettings('models');
  if (!query.data) return <Load error={query.error} />;
  return (
    <Editor
      key={query.data.instance_id}
      initial={query.data}
      refresh={() => void query.refetch()}
    />
  );
}

function Editor({ initial, refresh }: { initial: ModelSnapshot; refresh: () => void }) {
  const [saved, setSaved] = useState(initial);
  const [config, setConfig] = useState(saved.config);
  const [id, setId] = useState(config.default_model?.provider_id ?? config.providers[0]?.id);
  const [secret, setSecret] = useState<string | null | undefined>();
  const [visible, show] = useState(false);
  const [adding, add] = useState(false);
  const [template, setTemplate] = useState(0);
  const [newName, setNewName] = useState('');
  const [names, setNames] = useState<string[]>([]);
  const [manual, setManual] = useState('');
  const [editing, select] = useState<number | null>(null);
  const [busy, setBusy] = useState('');
  const [error, setError] = useState('');
  const [feedback, tell] = useState('');
  const [tested, setTested] = useState<Record<string, string>>({});
  const p = config.providers.find((item) => item.id === id);
  const assigned = config.default_model?.provider_id === id ? config.default_model?.model : null;
  const selected = editing ?? Math.max(0, p?.models.findIndex((m) => m.name === assigned) ?? 0);
  const current = p?.models[selected];
  const dirty = secret !== undefined || JSON.stringify(config) !== JSON.stringify(saved.config);
  const protectedKey = !!p && saved.secured.includes(p.id);
  const credential = p && secret !== undefined ? { provider_id: p.id, key: secret } : null;
  const expected = { instance_id: saved.instance_id, revision: saved.revision };
  useEffect(() => {
    if (!dirty && !busy) return;
    function leaving(e: Event) {
      if (busy || !window.confirm('模型设置还未保存。放弃更改并离开？')) e.preventDefault();
    }
    window.addEventListener('lifeprism-before-navigation', leaving);
    const dispose = registerQuitFlushHandler(async () => ({
      ok: !busy && window.confirm('模型设置还未保存。放弃更改并退出？'),
      reason: '请先处理模型设置中的更改',
    }));
    return () => {
      dispose();
      window.removeEventListener('lifeprism-before-navigation', leaving);
    };
  }, [dirty, busy]);
  function clear() {
    setError('');
    tell('');
    show(false);
    setSecret(undefined);
    setNames([]);
    select(null);
    setManual('');
  }
  function reset() {
    clear();
    setConfig(saved.config);
    if (!saved.config.providers.some((item) => item.id === id))
      setId(saved.config.providers[0]?.id);
    if (dirty && id) setTested({ ...tested, [id]: '' });
  }
  function switchTo(next: string) {
    if (next === id) return;
    if (dirty && !window.confirm('当前配置未保存，放弃更改并切换？')) return;
    reset();
    setId(next);
  }
  function change(patch: Partial<Provider>) {
    if (!p) return;
    const first = !p.models.length && patch.models?.[0];
    setConfig({
      ...config,
      default_model: first && config.providers.length === 1 && !config.default_model
        ? { provider_id: p.id, model: first.name } : config.default_model,
      providers: config.providers.map((item) => (item.id === id ? { ...item, ...patch } : item)),
    });
    setTested({ ...tested, [p.id]: '' });
    setError('');
    tell('');
    if ('adapter' in patch || 'base_url' in patch) setNames([]);
  }
  function changeProtocol(adapter: Provider['adapter']) {
    if (!p) return;
    const url = p.base_url.replace(/\/+$/, '');
    if (url === deepSeek || url === deepSeekAnthropic) {
      change({ adapter, base_url: adapter === 'anthropic' ? deepSeekAnthropic : deepSeek });
    } else change({ adapter });
  }
  function assign(slot: 'default_model' | 'classification_model', value: Binding | null) {
    setConfig({ ...config, [slot]: value });
    if (slot === 'default_model') select(null);
    setError('');
    tell('');
  }
  function editModel(patch: Partial<Model>) {
    if (p) change({ models: p.models.map((m, i) => (i === selected ? { ...m, ...patch } : m)) });
  }
  function addModel(name: string) {
    name = name.trim();
    if (!name || !p) return;
    const existing = p.models.findIndex((m) => m.name === name);
    if (existing >= 0) {
      select(existing);
      return;
    }
    change({ models: [...p.models, model(name)] });
    select(p.models.length);
    setManual('');
  }
  function removeModel() {
    if (!p || !current) return;
    if (
      [config.classification_model, config.default_model].some(
        (v) => v?.provider_id === id && v?.model === current.name,
      )
    ) {
      setError('请先在基础设置中更换或取消该模型的分配。');
      return;
    }
    change({ models: p.models.filter((_, i) => i !== selected) });
    select(null);
  }
  function create() {
    const next = preset(template);
    next.name = newName.trim() || next.name;
    const first = !saved.config.providers.length && next.models[0];
    setConfig({
      ...saved.config,
      providers: [...saved.config.providers, next],
      default_model: first ? { provider_id: next.id, model: first.name } : saved.config.default_model,
    });
    clear();
    setId(next.id);
    add(false);
  }
  async function save(next = config, removed = false) {
    setBusy('save');
    setError('');
    tell('');
    try {
      if (next.providers.some((a) => !a.name.trim() || !a.base_url.trim()))
        throw Error('请填写服务商名称和接口地址');
      if (!removed && secret === '') throw Error('请填写新密钥，或取消更换');
      const response = await requestSettings({
        kind: 'save',
        data: { ...expected, credential: removed ? null : credential, config: next },
      });
      setSaved(response);
      setConfig(response.config);
      window.dispatchEvent(new Event('lifeprism-models-saved'));
      refresh();
      setSecret(undefined);
      show(false);
      if (removed) {
        setId(response.config.providers[0]?.id);
        clear();
      }
      tell('已保存');
    } catch (e) {
      setError(message(e));
    } finally {
      setBusy('');
    }
  }
  function remove() {
    if (!p) return;
    if (!saved.config.providers.some((item) => item.id === p.id)) {
      if (window.confirm('放弃新服务商和未保存的更改？')) reset();
      return;
    }
    if ([config.default_model, config.classification_model].some((v) => v?.provider_id === p.id)) {
      setError('请先解除该服务商的功能分配。');
      return;
    }
    const warning = dirty ? '同时保存当前的功能分配更改。' : '';
    if (!window.confirm('确定移除 ' + p.name + ' 和对应密钥？' + warning)) return;
    void save({ ...config, providers: config.providers.filter((v) => v.id !== id) }, true);
  }
  async function probe(action: 'list' | 'test') {
    if (!p) return;
    setBusy(action);
    setError('');
    tell('');
    try {
      if (!p.base_url.trim()) throw Error('请先填写接口地址');
      if (secret === '') throw Error('请填写密钥或取消更换');
      const res = await requestSettings({
        kind: 'probe',
        data: { ...expected, credential, action, provider: p, model: current?.name ?? null },
      });
      if (action === 'list') {
        setNames(res.models);
        tell(
          res.models.length
            ? '已获取 ' + res.models.length + ' 个模型，可在列表中添加'
            : '未返回模型，请手动添加',
        );
      } else {
        setTested({ ...tested, [p.id]: current?.name ?? '' });
        tell('连接成功 · ' + res.elapsed_ms + ' ms');
      }
    } catch (e) {
      setError(message(e));
      if (action === 'test') setTested({ ...tested, [p.id]: '' });
    } finally {
      setBusy('');
    }
  }
  const disabled = !!busy;
  const fetchModels = (
    <button className="plain sub" onClick={() => void probe('list')}>
      <Download />
      {busy === 'list' ? '获取中…' : '获取模型列表'}
    </button>
  );
  const modelAdder = (
    <>
      <div className="flex model-add">
        <input
          className="grow"
          placeholder="输入模型名称或 ID"
          aria-label="模型名称"
          value={manual}
          onChange={(e) => setManual(e.target.value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter') addModel(manual);
          }}
        />
        <button onClick={() => addModel(manual)} disabled={!manual.trim()}>
          <Plus />
          添加模型
        </button>
      </div>
      {names.length > 0 && (
        <div className="flex model-add">
          <select
            className="grow"
            aria-label="可用模型"
            value=""
            onChange={(e) => addModel(e.target.value)}
          >
            <option value="">从接口返回的 {names.length} 个模型中选择…</option>
            {names.map((n) => (
              <option value={n} key={n}>
                {n}
              </option>
            ))}
          </select>
          <button className="icon" title="关闭列表" onClick={() => setNames([])}>
            <X />
          </button>
        </div>
      )}
    </>
  );
  const connection = p && (
    <div className="grid">
      <label className="field">
        服务商名称
        <input value={p.name} onChange={(e) => change({ name: e.target.value })} />
      </label>
      <label className="field">
        接入方式
        <select
          value={p.adapter}
          onChange={(e) => changeProtocol(e.target.value as Provider['adapter'])}
        >
          <option value="openai">OpenAI 协议</option>
          <option value="anthropic">Anthropic Messages</option>
          <option value="custom">自定义 · OpenAI 兼容接口</option>
        </select>
      </label>
      <label className="field full">
        接口地址
        <input
          placeholder="https://example.com/v1"
          spellCheck={false}
          value={p.base_url}
          onChange={(e) => change({ base_url: e.target.value.trim() })}
        />
      </label>
      {protectedKey && (
        <small className="full">更改接口地址或协议后，请重新填写或移除密钥。</small>
      )}
    </div>
  );
  return (
    <>
      <header>
        <div>
          <h1>模型服务</h1>
          <p>选择聊天使用的默认模型，也可以为电脑活动单独指定分类模型。</p>
        </div>
        <button
          disabled={disabled}
          onClick={() => {
            if (dirty && !window.confirm('放弃当前更改并添加服务商？')) return;
            reset();
            setNewName('');
            setTemplate(0);
            add(true);
          }}
        >
          <Plus />
          添加服务商
        </button>
      </header>
      {adding && (
        <Modal title="添加服务商" onClose={() => add(false)}>
          <label className="field">
            服务商模板
            <select value={template} onChange={(e) => setTemplate(+e.target.value)}>
              {presets.map(([label], i) => (
                <option key={label} value={i}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label className="field">
            显示名称
            <input
              maxLength={120}
              placeholder={presets[template]?.[0]}
              value={newName}
              onChange={(e) => setNewName(e.target.value)}
            />
          </label>
          <div className="flex end">
            <button onClick={() => add(false)}>取消</button>
            <button className="primary" onClick={create}>
              添加并配置
            </button>
          </div>
        </Modal>
      )}
      {!p ? (
        <Panel title="选择第一个服务商">
          <p className="intro">从预设开始，或接入自己的 OpenAI 兼容服务。</p>
          <div className="presets">
            {presets.map(([label], i) => (
              <button
                key={label}
                aria-label={label}
                onClick={() => {
                  setTemplate(i);
                  setNewName('');
                  add(true);
                }}
              >
                <Brand name={label} />
                <strong>{label}</strong>
                <small>
                  {['DeepSeek API', 'OpenAI API', '本地模型', 'Messages API', '兼容接口'][i]}
                </small>
              </button>
            ))}
          </div>
          <p className="privacy">
            <ShieldCheck />
            设置仅在本机生效，API Key 由 Windows 凭据管理器保管。
          </p>
        </Panel>
      ) : (
        <>
          <div className="providers">
            {config.providers.map((item) => (
              <button
                key={item.id}
                disabled={disabled}
                aria-pressed={id === item.id}
                title={item.name}
                className={'provider ' + (id === item.id ? 'selected' : '')}
                onClick={() => switchTo(item.id)}
              >
                <span className="logo">
                  <Brand name={item.name} />
                </span>
                <span>
                  <strong>{item.name || '未命名服务商'}</strong>
                  <span className="small">
                    <i className={'dot ' + (tested[item.id] ? '' : 'gray')} />
                    {tested[item.id] ? '已连接' : '未测试'} · {item.models.length} 个模型
                  </span>
                </span>
                {item.id === id && (
                  <span className="ok">
                    <Check />
                  </span>
                )}
              </button>
            ))}
          </div>
          <fieldset className="model-editor" disabled={disabled}>
            <Panel
              title={
                <>
                  <Cable />
                  基础设置
                </>
              }
              action={
                <div className="flex">
                  {dirty && <span className="editmark">未保存</span>}
                  <button
                    title="移除服务商"
                    aria-label="移除服务商"
                    className="icon danger"
                    onClick={remove}
                  >
                    <Trash2 />
                  </button>
                </div>
              }
            >
              <div className="grid">
                <div className="field full">
                  <span>API Key</span>
                  <div className="input">
                    {secret != null ? (
                      <>
                        <input
                          aria-label="新密钥"
                          autoComplete="new-password"
                          spellCheck={false}
                          type={visible ? 'text' : 'password'}
                          placeholder="输入新的 API Key"
                          value={secret}
                          onChange={(e) => {
                            setSecret(e.target.value);
                            change({});
                          }}
                        />
                        <button
                          className="icon"
                          title="显示或隐藏新密钥"
                          onClick={() => show(!visible)}
                        >
                          {visible ? <EyeOff /> : <Eye />}
                        </button>
                      </>
                    ) : (
                      <span className="grow small">
                        {secret === null
                          ? '保存后将移除密钥'
                          : protectedKey
                            ? '••••••••••••　已保存'
                            : '未配置，本地服务可留空'}
                      </span>
                    )}
                    {secret !== undefined ? (
                      <button
                        className="plain sub"
                        onClick={() => {
                          show(false);
                          setSecret(undefined);
                          change({});
                        }}
                      >
                        取消修改
                      </button>
                    ) : (
                      <>
                        <button
                          className="plain sub"
                          onClick={() => {
                            setSecret('');
                            change({});
                          }}
                        >
                          {protectedKey ? '更换' : '填写密钥'}
                        </button>
                        {protectedKey && (
                          <button
                            className="plain danger"
                            onClick={() => {
                              setSecret(null);
                              change({});
                            }}
                          >
                            移除
                          </button>
                        )}
                      </>
                    )}
                  </div>
                  <small>
                    <ShieldCheck />
                    密钥保存在本机的 Windows 凭据管理器中。
                  </small>
                </div>
                <label className="field">
                  默认模型
                  <Assignment
                    label="默认模型"
                    value={config.default_model}
                    config={config}
                    empty="未指定"
                    onChange={(v) => assign('default_model', v)}
                  />
                </label>
                <label className="field">
                  窗口自动分类
                  <Assignment
                    label="窗口自动分类"
                    value={config.classification_model}
                    config={config}
                    empty="跟随默认模型"
                    onChange={(v) => assign('classification_model', v)}
                  />
                </label>
              </div>
              {!config.default_model && (
                <p className="model-missing">请选择默认模型并保存，才能向小屿发送消息。</p>
              )}
              {!current && (
                <div className="model-section">
                  {connection}
                  {modelAdder}
                  {fetchModels}
                </div>
              )}
              <details key={p.id}>
                <summary>
                  <SlidersHorizontal />
                  高级设置
                  <span>模型参数、请求策略与接口</span>
                  <ChevronDown />
                </summary>
                {current && (
                  <div className="model-section">
                    <div className="paneltitle">
                      <h3><Boxes />模型参数</h3>
                      {fetchModels}
                    </div>
                    <div className="options">
                      {p.models.map((m, i) => (
                        <button
                          key={m.name}
                          aria-pressed={i === selected}
                          className={i === selected ? 'chosen' : ''}
                          onClick={() => {
                            select(i);
                            tell('');
                            setError('');
                          }}
                        >
                          {m.name}
                          {tested[p.id] === m.name && <Check />}
                        </button>
                      ))}
                    </div>
                    <div className="grid">
                      <label className="field">
                        温度（Temperature）
                        <input
                          type="number"
                          min={0}
                          max={2}
                          step=".1"
                          placeholder="使用模型默认值"
                          value={current.temperature ?? ''}
                          onChange={(e) =>
                            editModel({ temperature: e.target.value === '' ? null : +e.target.value })
                          }
                        />
                      </label>
                      <label className="field">
                        最大输出 Token
                        <input
                          type="number"
                          min={1}
                          max={131072}
                          value={current.max_tokens}
                          onChange={(e) => editModel({ max_tokens: +e.target.value })}
                        />
                      </label>
                    </div>
                    <button className="plain danger" onClick={removeModel}>
                      <Trash2 />
                      移除这个模型
                    </button>
                    {modelAdder}
                  </div>
                )}
                <div className="model-section">
                  <h3>请求策略</h3>
                  <div className="grid">
                    <label className="field">
                      超时秒数
                      <input
                        type="number"
                        min={1}
                        max={120}
                        value={p.timeout}
                        onChange={(e) => change({ timeout: +e.target.value })}
                      />
                    </label>
                    <label className="field">
                      重试次数
                      <input
                        type="number"
                        min={0}
                        max={3}
                        value={p.retries}
                        onChange={(e) => change({ retries: +e.target.value })}
                      />
                    </label>
                  </div>
                </div>
                {current && (
                  <div className="model-section">
                    <h3>连接配置</h3>
                    {connection}
                  </div>
                )}
              </details>
            </Panel>
            <div className="bar stickybar">
              <button
                disabled={!current}
                title="发送固定测试消息，不发送个人记录"
                onClick={() => void probe('test')}
              >
                <Cable />
                {busy === 'test' ? '测试中…' : '测试连接'}
              </button>
              <span
                role="status"
                className={'small grow ' + (error ? 'danger' : feedback ? 'green' : '')}
              >
                {feedback && !error && <CircleCheck />}
                {error ||
                  feedback ||
                  (current ? '仅向 ' + current.name + ' 发送固定测试消息' : '请先添加模型')}
              </span>
              <button className="plain" onClick={reset}>
                重置
              </button>
              <button className="primary" disabled={!dirty} onClick={() => void save()}>
                {busy === 'save' ? '保存中…' : '保存更改'}
              </button>
            </div>
          </fieldset>
        </>
      )}
    </>
  );
}
