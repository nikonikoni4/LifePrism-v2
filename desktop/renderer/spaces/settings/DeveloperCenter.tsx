import { useState } from 'react';
import { recordToolLabels } from '@renderer/shared/recordToolLabels';
import { useQuery } from '@tanstack/react-query';
import { ChevronRight, FlaskConical, RefreshCw, Wrench } from 'lucide-react';
import type { MonitorPage, Results } from '@bridge/settings';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { formatLocalDateTime, useToday } from '@renderer/shared/time';
import { Load, Panel } from './parts';
import { describeRunFailure, describeToolFailure } from './diagnostics';
import './developer.css';
import { ClassificationMonitor } from './ClassificationMonitor';
import type { PageNavContext } from '@renderer/shared/navigation';

type Run = MonitorPage['runs'][number];
type Tool = MonitorPage['by_tool'][number];
const pageSize = 15;
const names: Record<string, string> = {
  ...recordToolLabels,
  agent_list_files: '浏览文件',
  agent_read_file: '读取文件',
  agent_write_file: '写入文件',
  agent_edit_file: '编辑文件',
  unknown: '未注册工具',
};
const outcomes = {
  completed: '已完成',
  success: '成功',
  failed: '失败',
  cancelled: '已取消',
  interrupted: '已中断',
  running: '进行中',
  denied: '权限拒绝',
};
const count = (n: number | null) => (n == null ? '—' : n.toLocaleString('zh-CN'));
const elapsed = (n: number | null) =>
  n == null ? '—' : n >= 1000 ? `${(n / 1000).toFixed(2)} 秒` : `${Math.round(n)} 毫秒`;
const percent = (ok: number, valid: number) => (valid ? `${+((100 * ok) / valid).toFixed(1)}%` : '—');
const calls = (t: Tool) => t.success + t.failed + t.denied + t.interrupted + t.cancelled + t.running;
const modelUsage = (r: Run | MonitorPage['totals']) =>
  r.input_tokens === null && r.output_tokens === null
    ? '—'
    : count((r.input_tokens ?? 0) + (r.output_tokens ?? 0));

function Summary({ page }: { page: MonitorPage }) {
  const t = page.totals;
  const ok = page.by_tool.reduce((n, tool) => n + tool.success, 0);
  const valid = ok + page.by_tool.reduce((n, tool) => n + tool.failed, 0);
  const total = page.by_tool.reduce((n, tool) => n + calls(tool), 0);
  const other = (['cancelled', 'interrupted', 'running'] as const)
    .filter((k) => t[k])
    .map((k) => `${t[k]} ${outcomes[k]}`);
  return (
    <div className="dev-summary panel">
      <div>
        <span>对话执行</span>
        <strong>{count(t.total)}</strong>
        <small>
          {t.completed} 完成 · {t.failed} 失败
          {other.length > 0 && ' · ' + other.join(' · ')}
        </small>
      </div>
      <div>
        <span>平均执行耗时</span>
        <strong>{elapsed(t.average_ms)}</strong>
        <small>{t.requests} 次模型请求</small>
      </div>
      <div>
        <span>工具执行成功率</span>
        <strong>{percent(ok, valid)}</strong>
        <small>
          {valid ? `${ok} / ${valid} 成功` : '暂无有效样本'} · 共 {total} 次
        </small>
      </div>
      <div>
        <span>已上报 Token</span>
        <strong>{modelUsage(t)}</strong>
        <small>{t.requests ? `${t.reported} / ${t.requests} 请求完整上报` : '暂无用量报告'}</small>
      </div>
    </div>
  );
}

function ToolStats({ data, select }: { data: Tool[]; select: (name: string) => void }) {
  return (
    <Panel title="工具调用" action={<small>仅成功和失败参与成功率计算</small>}>
      {data.length ? (
        <div className="dev-scroll lp-scrollbar-x">
          <table>
            <thead>
              <tr>
                <th>工具</th>
                <th>调用</th>
                <th>成功 / 有效</th>
                <th>成功率</th>
                <th>平均耗时</th>
              </tr>
            </thead>
            <tbody>
              {data.map((t) => {
                const valid = t.success + t.failed;
                const extra = (['denied', 'cancelled', 'interrupted', 'running'] as const)
                  .filter((k) => t[k])
                  .map((k) => `${outcomes[k]} ${t[k]}`);
                return (
                  <tr key={t.name}>
                    <td>
                      <button className="plain sub" onClick={() => select(t.name)} title={t.name}>
                        {names[t.name] ?? t.name}
                      </button>
                      {extra.length > 0 && <small>{extra.join(' · ')}</small>}
                    </td>
                    <td>{calls(t)}</td>
                    <td>
                      {t.success} / {valid}
                    </td>
                    <td>
                      <span className="dev-rate">
                        {valid > 0 && (
                          <meter
                            min={0}
                            max={valid}
                            value={t.success}
                            aria-label={`${names[t.name] ?? t.name}成功率`}
                          />
                        )}
                        {percent(t.success, valid)}
                      </span>
                    </td>
                    <td>{elapsed(t.average_ms)}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      ) : (
        <p className="dev-note">这些对话没有调用工具。</p>
      )}
    </Panel>
  );
}

const eventNames: Record<string, string> = {
  'turn/start': '开始对话',
  'turn/end': '结束对话',
  'user/message': '用户消息',
  'step/start': '开始步骤',
  'step/end': '结束步骤',
  'request/header': '请求配置',
  'request/header · 沿用': '沿用请求配置',
  'assistant/message': '模型回复',
  'text-chunk': '流式片段',
  'tool/call': '工具调用',
  'tool/result': '工具结果',
  'llm/retry': '模型重试',
  'agent/error-handle': '错误处理',
};

function SessionTrace({ id, turn }: { id: string; turn: number }) {
  const [trace, setTrace] = useState<Results['sessionTrace'] | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(false);
  async function load(action: 'read' | 'reveal') {
    setError(false);
    if (action === 'read' && trace) {
      setTrace(null);
      return;
    }
    setBusy(true);
    try {
      const result = await requestSettings({ kind: 'sessionTrace', id, turn, action });
      if (action === 'read') setTrace(result);
    } catch {
      setError(true);
    } finally {
      setBusy(false);
    }
  }
  return (
    <div className="dev-trace">
      <div className="dev-trace-actions">
        <strong>会话第 {turn} 轮</strong>
        <button disabled={busy} aria-expanded={!!trace} onClick={() => void load('read')}>
          {trace ? '收起执行轨迹' : '查看执行轨迹'}
        </button>
        <button disabled={busy} className="plain sub" onClick={() => void load('reveal')}>
          定位会话文件
        </button>
      </div>
      <p>会话文件会在兼容的配对设备间同步，含消息、提示词、模型推理和工具原文，请谨慎分享。</p>
      {error && <p role="alert">无法读取本轮记录。请检查会话文件，或在执行结束后重试。</p>}
      {trace?.imported && <p>这轮从旧版聊天记录导入，仅保留问答。</p>}
      {trace && (
        <div className="dev-events">
          {trace.events.map(({ step, type, json }, index) => (
            <div key={index}>
              {step != null && step > 0 && trace.events[index - 1]?.step !== step && (
                <strong>步骤 {step}</strong>
              )}
              <details>
                <summary>
                  <ChevronRight aria-hidden="true" />
                  {Object.hasOwn(eventNames, type) ? eventNames[type] : '会话事件'} <code>{type}</code>
                </summary>
                <pre>{json}</pre>
              </details>
            </div>
          ))}
        </div>
      )}
      {trace?.truncated && <p>仅预览部分内容，完整记录请查看会话文件。</p>}
    </div>
  );
}

function RunDetails({ run, tool }: { run: Run; tool: string }) {
  const [expanded, setExpanded] = useState(false);
  const selected = tool ? run.calls.filter((c) => c.name === tool) : run.calls;
  const failures = selected.filter((c) => c.outcome === 'failed').length;
  const issue = run.failure && describeRunFailure(run.failure);
  const noFollowupRecorded =
    run.failure === 'agent' &&
    run.requests === 1 &&
    run.calls.length > 0 &&
    run.calls.every((call) => call.outcome === 'success');
  return (
    <details className="dev-run" onToggle={(e) => setExpanded(e.currentTarget.open)}>
      <summary>
        <ChevronRight />
        <span>{formatLocalDateTime(run.started_at, { seconds: true })}</span>
        <span className="dev-model" title={run.model}>
          {run.model}
        </span>
        <span className={failures ? 'dev-failed' : ''}>
          {selected.length} 次调用{failures > 0 && ` · ${failures} 失败`}
        </span>
        <span>{elapsed(run.duration_ms)}</span>
        <span className={`dev-state dev-${run.state}`}>{outcomes[run.state]}</span>
      </summary>
      <div className="dev-detail">
        <p>
          消息 #{run.number} · 第 {run.attempt} 次执行 · {run.requests} 次模型请求
          {tool && ` · 展示全部 ${run.calls.length} 次工具调用`}
        </p>
        <p>
          输入 {count(run.input_tokens)} · 输出 {count(run.output_tokens)} Token
          {run.reported < run.requests && '（用量上报不完整）'}
        </p>
        {issue && (
          <div className="dev-issue">
            <span>{issue[0]}</span>
            <strong>{issue[1]}</strong>
            <p>
              {noFollowupRecorded
                ? `${run.calls.length} 次工具调用均成功，未记录后续模型请求。`
                : issue[2]}
            </p>
          </div>
        )}
        {run.calls.length ? (
          <ol>
            {run.calls.map((call, i) => {
              const problem = call.failure && describeToolFailure(call.failure);
              return (
                <li key={i}>
                  <span>
                    {i + 1}. {names[call.name] ?? call.name}
                  </span>
                  {names[call.name] && call.name !== 'unknown' && <code>{call.name}</code>}
                  <span className={`dev-state dev-${call.outcome}`}>
                    {problem ? problem[0] : outcomes[call.outcome]}
                  </span>
                  <span>{elapsed(call.duration_ms)}</span>
                  {problem && <p>{problem[1]}</p>}
                </li>
              );
            })}
          </ol>
        ) : (
          <p>本次未调用工具</p>
        )}
        {expanded && run.trace_id && run.trace_turn && (
          <SessionTrace key={run.trace_id + run.trace_turn} id={run.trace_id} turn={run.trace_turn} />
        )}
      </div>
    </details>
  );
}

function DailyMonitor() {
  const [days, setDays] = useState(7);
  const [model, setModel] = useState('');
  const [tool, setTool] = useState('');
  const [offset, setOffset] = useState(0);
  const today = useToday();
  const midnight = new Date(today + 'T00:00:00');
  const end = midnight.setDate(midnight.getDate() + 1);
  const start = days ? midnight.setDate(midnight.getDate() - days) : 0;
  const connection = useBackendStatusStore((s) => s.status.connectionGen);
  const filter = { start, end, model: model || null, tool: tool || null, offset, limit: pageSize };
  const query = useQuery({
    queryKey: ['settings', 'monitor', connection, filter],
    queryFn: () => requestSettings({ kind: 'monitor', data: filter }),
    refetchInterval: 15000,
    retry: false,
  });
  const page = query.data;
  function filterTool(name: string) {
    setTool(name);
    setOffset(0);
  }
  return (
    <>
      <div className="dev-filters">
        <select
          aria-label="统计时间"
          value={days}
          onChange={(e) => {
            setDays(Number(e.target.value));
            filterTool('');
            setModel('');
          }}
        >
          <option value="1">今天</option>
          <option value="7">近 7 天</option>
          <option value="30">近 30 天</option>
          <option value="0">全部时间</option>
        </select>
        <select
          aria-label="筛选模型"
          value={model}
          onChange={(e) => {
            setModel(e.target.value);
            setOffset(0);
          }}
        >
          <option value="">全部模型</option>
          {(page?.models ?? (model ? [model] : [])).map((m) => (
            <option key={m} value={m}>
              {m}
            </option>
          ))}
        </select>
        <select aria-label="筛选工具" value={tool} onChange={(e) => filterTool(e.target.value)}>
          <option value="">全部工具</option>
          {(page?.tools ?? (tool ? [tool] : [])).map((n) => (
            <option key={n} value={n}>
              {names[n] ?? n}
            </option>
          ))}
        </select>
        <button
          className="icon"
          disabled={query.isFetching}
          aria-label="刷新监控"
          title="刷新监控"
          onClick={() => void query.refetch()}
        >
          <RefreshCw />
        </button>
      </div>
      {query.error && <Load error={query.error} />}
      {!page && !query.error && <p role="status">正在读取运行记录…</p>}
      {page && (
        <>
          <Summary page={page} />
          {page.totals.total ? (
            <>
              <ToolStats data={page.by_tool} select={filterTool} />
              <Panel
                title="执行记录"
                action={
                  <small>
                    {tool ? '含所选工具的完整执行' : '手动重试单独统计'} · {page.totals.total} 次
                  </small>
                }
              >
                {page.runs.map((run) => (
                  <RunDetails run={run} tool={tool} key={`${run.number}-${run.attempt}`} />
                ))}
                {(offset > 0 || page.totals.total > pageSize) && (
                  <div className="flex end dev-pages">
                    <button disabled={!offset} onClick={() => setOffset(offset - pageSize)}>
                      上一页
                    </button>
                    <small>第 {offset / pageSize + 1} 页</small>
                    <button
                      disabled={offset + pageSize >= page.totals.total}
                      onClick={() => setOffset(offset + pageSize)}
                    >
                      下一页
                    </button>
                  </div>
                )}
              </Panel>
            </>
          ) : (
            <div className="panel dev-placeholder">
              <Wrench />
              <h2>暂无执行记录</h2>
              <p>
                {model || tool
                  ? '尝试切换模型、工具或时间范围。'
                  : '使用聊天助手后，可在这里查看执行耗时、用量和工具调用。'}
              </p>
            </div>
          )}
          <p className="dev-note">仅统计本机执行。监控数据已脱敏，完整执行轨迹随会话文件同步。</p>
        </>
      )}
    </>
  );
}

export function DeveloperCenter({
  initialRun,
  nav,
}: { initialRun?: string; nav?: PageNavContext } = {}) {
  const [tab, setTab] = useState<'monitor' | 'evaluation' | 'classification'>(
    initialRun ? 'classification' : 'monitor',
  );
  return (
    <div className="dev-center">
      <header>
        <h1>开发者中心</h1>
      </header>
      <div className="dev-tabs" role="group" aria-label="开发者工具">
        <button aria-pressed={tab === 'monitor'} onClick={() => setTab('monitor')}>
          Agent 监控
        </button>
        <button aria-pressed={tab === 'classification'} onClick={() => setTab('classification')}>
          分类监控
        </button>
        <button aria-pressed={tab === 'evaluation'} onClick={() => setTab('evaluation')}>
          Agent 评测
        </button>
      </div>
      {tab === 'monitor' ? (
        <DailyMonitor />
      ) : tab === 'classification' ? (
        <ClassificationMonitor initialRun={initialRun} nav={nav} />
      ) : (
        <div className="dev-placeholder panel">
          <FlaskConical />
          <h2>Agent 评测尚未开放</h2>
          <p>后续将通过独立用例评估任务完成情况、回答质量、个人记忆与 RAG 检索效果。</p>
        </div>
      )}
    </div>
  );
}
