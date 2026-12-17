import { useState } from 'react';
import { ChevronRight, RefreshCw } from 'lucide-react';
import type { Classification } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Load, Panel, Row, Switch, message, useSettings } from './parts';

const fields = [
  ['interval_minutes', '处理间隔', '定期处理新记录，模型请求不会阻塞采集。', '分钟', 1440],
  ['minimum_seconds', '最短时长', '保留原始记录，跳过更短的片段。', '秒', 3600],
  ['long_seconds', '长时活动阈值', '多用途应用达到此时长后，先分析标题再分类。', '秒', 86400],
] as const;

export function ClassificationPanel({ models }: { models: () => void }) {
  const query = useSettings('classification', 4000);
  const providers = useSettings('models');
  const [draft, edit] = useState<Classification | null>(null);
  const [apps, setApps] = useState<string | null>(null);
  const [error, fail] = useState('');
  const [feedback, report] = useState('');
  const [busy, lock] = useState(false);
  const state = query.data;
  if (!state) return <Load error={query.error} />;
  const config = draft ?? state.config;
  const assignments = providers.data?.config;
  const ref = assignments?.classification_model ?? assignments?.default_model;
  const provider = assignments?.providers.find((p) => p.id === ref?.provider_id);
  const invalid =
    fields.some(
      ([key, , , , max]) => !Number.isInteger(config[key]) || config[key] < 1 || config[key] > max,
    ) || config.minimum_seconds > config.long_seconds;
  const list =
    apps === null
      ? config.multipurpose
      : [
          ...new Set(
            apps
              .split(/[,，、\n]+/)
              .map((s) => s.trim())
              .filter(Boolean)
              .map((s) => s.toLowerCase().replace(/\.exe$/, '')),
          ),
        ];
  const invalidApps = list.length > 128 || list.some((s) => !s || s.length > 160);

  async function apply(action: Classification | 'runClassification' | 'retryClassification') {
    lock(true);
    fail('');
    report('');
    try {
      if (typeof action === 'string') {
        await requestSettings({ kind: action });
        report(action === 'runClassification' ? '已请求处理' : '已请求补分');
      } else {
        await requestSettings({ kind: 'setClassification', data: action });
        edit(null);
        setApps(null);
      }
      await query.refetch();
    } catch (e) {
      fail(message(e));
    } finally {
      lock(false);
    }
  }

  return (
    <Panel
      title="数据处理与分类"
      action={
        <button className="plain sub" onClick={models}>
          模型服务
          <ChevronRight />
        </button>
      }
      footer={
        <div className="bar">
          <span className="small grow" role="status">
            {state.running ? '处理中 · ' : feedback && feedback + ' · '}已分类 {state.classified} · 待处理 {state.pending}{' '}
            · 失败 {state.failed}
          </span>
          <button
            disabled={busy || state.running || !!draft}
            onClick={() => void apply('runClassification')}
          >
            <RefreshCw />
            立即处理
          </button>
          <button
            disabled={busy || state.running || !!draft || !state.config.enabled || !ref}
            onClick={() => void apply('retryClassification')}
          >
            补分未分类记录
          </button>
        </div>
      }
    >
      <Row
        label="窗口自动分类"
        description={
          <>
            开启后，新记录和历史未分类记录会先匹配本地缓存。未命中时，应用名和窗口标题将发送给所选模型，可能产生费用。关闭后仅在本机处理。
            <br />
            {ref
              ? `当前模型 · ${provider?.name} / ${ref.model}`
              : '请先在模型服务中指定分类模型或默认模型。'}
          </>
        }
      >
        <Switch
          label="窗口自动分类"
          value={state.config.enabled}
          disabled={busy || (!state.config.enabled && (!ref || !!draft))}
          onChange={(enabled) => void apply({ ...state.config, enabled })}
        />
      </Row>
      {fields.map(([key, label, description, unit, max]) => (
        <Row key={key} label={label} description={description}>
          <div className="flex">
            <input
              type="number"
              aria-label={label}
              min={1}
              max={max}
              disabled={busy}
              value={config[key] || ''}
              onChange={(e) => edit({ ...config, [key]: +e.target.value })}
            />
            {unit}
          </div>
        </Row>
      ))}
      <Row
        label="多用途应用"
        description="按应用和标题分别分类。进程名用逗号分隔，其余应用按名称分类。"
      >
        <input
          className="grow multipurpose-apps"
          aria-label="多用途应用"
          disabled={busy}
          value={apps ?? config.multipurpose.join(', ')}
          onChange={(e) => {
            setApps(e.target.value);
            edit(config);
          }}
        />
      </Row>
      {draft && (
        <div className="flex end">
          <button
            disabled={busy}
            onClick={() => {
              edit(null);
              setApps(null);
            }}
          >
            取消
          </button>
          <button
            className="primary"
            disabled={busy || invalid || invalidApps}
            onClick={() => void apply({ ...draft, multipurpose: list })}
          >
            应用分类参数
          </button>
        </div>
      )}
      {invalid && <p className="danger">请输入范围内的正整数，长时活动阈值不能小于最短时长。</p>}
      {invalidApps && <p className="danger">最多填写 128 个应用，每个名称限 1 至 160 个字符。</p>}
      {(error || state.error || query.error || providers.error) && (
        <p className="danger" role="alert">
          {error || state.error || message(query.error || providers.error)}
        </p>
      )}
    </Panel>
  );
}
