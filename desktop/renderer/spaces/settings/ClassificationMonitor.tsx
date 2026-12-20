import { useState } from 'react';
import { useMutation, useQuery } from '@tanstack/react-query';
import { ArrowLeft, ChevronRight, RefreshCw } from 'lucide-react';
import type { Results } from '@bridge/settings';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import {
  formatLocalDateTime,
  formatLocalClock,
  isoToLocalDateKey,
  useToday,
} from '@renderer/shared/time';
import type { PageNavContext } from '@renderer/shared/navigation';
import { Load, Panel, Row, Switch, useSettings } from './parts';

type Detail = Results['classificationDetail'];
type Run = Detail['run'];
type Props = { initialRun?: string; nav?: PageNavContext };
const statuses = { success: '成功', partial: '部分完成', failed: '失败', skipped: '未分类' };
const outcomes = {
  model: '模型',
  cache: '缓存',
  filtered: '已过滤',
  waiting: '等待开启',
  skipped: '已跳过',
  abstained: '无法判断',
  failed: '失败',
};
const duration = (time: number) => (time < 1000 ? time + ' ms' : (time / 1000).toFixed(1) + ' 秒');
const rate = (n: number, total: number) => (total ? ((n * 100) / total).toFixed(1) + '%' : '—');
const stamp = (iso: string) => formatLocalDateTime(iso, { seconds: true });
const size = 15;

function Status({ run }: { run: Run }) {
  return (
    <span className={'dev-state dev-' + (run.status === 'partial' ? 'denied' : run.status)}>
      {statuses[run.status]}
    </span>
  );
}

function Queue() {
  const state = useSettings('classification', 4000);
  const toggle = useMutation({
    mutationFn: (enabled: boolean) =>
      requestSettings({ kind: 'setClassificationTrace', data: { enabled } }),
    onSuccess: async () => {
      await state.refetch();
    },
  });
  const data = state.data;
  if (!data) return <Load error={state.error} />;
  return (
    <Panel
      title="当前队列"
      action={
        <small>
          {data.running
            ? '正在分类'
            : data.config.enabled
              ? '每 ' + data.config.interval_minutes + ' 分钟自动处理'
              : '自动分类已关闭'}{' '}
          · 最近检查 {data.last_checked ? formatLocalClock(data.last_checked, { seconds: true }) : '—'}
        </small>
      }
    >
      <div className="classify-counts">
        <span>
          待处理 <b>{data.pending - data.retrying}</b>
        </span>
        <span>
          等待重试 <b>{data.retrying}</b>
        </span>
        <span>
          已停止重试 <b>{data.failed}</b>
        </span>
      </div>
      {data.monitor_error && <p className="danger">{data.monitor_error}</p>}
      <Row
        label="保存原始调用轨迹"
        description="包含窗口标题、提示词和模型返回，仅保存在本机 7 天。关闭后停止记录。"
      >
        <Switch
          label="保存原始调用轨迹"
          value={data.trace_enabled}
          disabled={data.running || toggle.isPending}
          onChange={(v) => toggle.mutate(v)}
        />
      </Row>
      {toggle.error && <Load error={toggle.error} />}
    </Panel>
  );
}

function History({ open }: { open: (id: string) => void }) {
  const [days, setDays] = useState(1);
  const [status, setStatus] = useState<Run['status'] | ''>('');
  const [trigger, setTrigger] = useState<Run['trigger'] | ''>('');
  const [offset, setOffset] = useState(0);
  const today = useToday();
  const midnight = new Date(today + 'T00:00:00');
  const end = midnight.setDate(midnight.getDate() + 1);
  const start = midnight.setDate(midnight.getDate() - days);
  const filter = { start, end, status: status || null, trigger: trigger || null, offset, limit: size };
  const gen = useBackendStatusStore((s) => s.status.connectionGen);
  const query = useQuery({
    queryKey: ['settings', 'classificationMonitor', gen, filter],
    queryFn: () => requestSettings({ kind: 'classificationMonitor', data: filter }),
    refetchInterval: 8000,
    retry: false,
  });
  const page = query.data;
  const success = page ? page.cached + page.classified : 0;
  const eligible = success + (page?.failed ?? 0) + (page?.abstained ?? 0);
  return (
    <>
      <div className="dev-filters">
        <select
          aria-label="分类统计时间"
          value={days}
          onChange={(e) => {
            setDays(Number(e.target.value));
            setOffset(0);
          }}
        >
          <option value={1}>今天</option>
          <option value={7}>近 7 天</option>
          <option value={30}>近 30 天</option>
        </select>
        <select
          aria-label="分类状态"
          value={status}
          onChange={(e) => {
            setStatus(e.target.value as typeof status);
            setOffset(0);
          }}
        >
          <option value="">全部状态</option>
          {Object.entries(statuses).map(([id, text]) => (
            <option key={id} value={id}>
              {text}
            </option>
          ))}
        </select>
        <select
          aria-label="分类触发方式"
          value={trigger}
          onChange={(e) => {
            setTrigger(e.target.value as typeof trigger);
            setOffset(0);
          }}
        >
          <option value="">全部触发方式</option>
          <option value="auto">自动</option>
          <option value="manual">手动</option>
        </select>
        <button
          className="icon"
          aria-label="刷新分类监控"
          disabled={query.isFetching}
          onClick={() => void query.refetch()}
        >
          <RefreshCw />
        </button>
      </div>
      {query.error && <Load error={query.error} />}
      {page && (
        <div className="dev-summary panel">
          <div>
            处理活动<strong>{page.total}</strong>
            <small>{page.count} 次执行</small>
          </div>
          <div>
            分类成功率<strong>{rate(success, eligible)}</strong>
            <small>
              已分类 {success} / {eligible}
            </small>
          </div>
          <div>
            缓存命中率<strong>{rate(page.cached, eligible)}</strong>
            <small>命中 {page.cached} 条</small>
          </div>
          <div>
            模型请求<strong>{page.requests}</strong>
            <small>包含请求重试</small>
          </div>
        </div>
      )}
      <Queue />
      {query.isPending && <p role="status">正在读取分类记录…</p>}
      {page && (
        <Panel title="执行记录" action={<small>共 {page.count} 次</small>}>
          {!page.runs.length ? (
            <p className="dev-note">当前条件下暂无分类记录。定时检查没有新活动时不生成记录。</p>
          ) : (
            <div className="dev-scroll lp-scrollbar-x">
              <table>
                <thead>
                  <tr>
                    {['执行时间', '触发', '处理', '缓存', '模型成功', '失败', '耗时', '状态', ''].map(
                      (k) => (
                        <th key={k}>{k}</th>
                      ),
                    )}
                  </tr>
                </thead>
                <tbody>
                  {page.runs.map((r) => (
                    <tr key={r.id} className="classify-run" onClick={() => open(r.id)}>
                      <td>
                        <button
                          className="plain sub"
                          onClick={(e) => {
                            e.stopPropagation();
                            open(r.id);
                          }}
                        >
                          {stamp(r.started_at)}
                        </button>
                      </td>
                      <td>{r.trigger === 'auto' ? '自动' : '手动'}</td>
                      <td>{r.total}</td>
                      <td>{r.cached}</td>
                      <td>{r.classified}</td>
                      <td className={r.failed ? 'danger' : ''}>{r.failed}</td>
                      <td>{duration(r.duration_ms)}</td>
                      <td>
                        <Status run={r} />
                      </td>
                      <td>
                        <ChevronRight size={14} />
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {(page.count > size || offset > 0) && (
            <div className="flex end dev-pages">
              <button disabled={!offset} onClick={() => setOffset(offset - size)}>
                上一页
              </button>
              <small>第 {offset / size + 1} 页</small>
              <button disabled={offset + size >= page.count} onClick={() => setOffset(offset + size)}>
                下一页
              </button>
            </div>
          )}
        </Panel>
      )}
      <p className="dev-note">
        仅统计本机近 30
        天的执行记录。按活动处理次数统计，重试另计。成功率和命中率均排除过滤、等待及跳过的记录。
      </p>
    </>
  );
}

function Items({ data, nav, errors = false }: { data: Detail; nav?: PageNavContext; errors?: boolean }) {
  const [limit, more] = useState(50);
  const items = errors ? data.items.filter((it) => it.error) : data.items;
  if (!items.length) return <p className="dev-note">{errors ? '没有异常活动' : '本次没有处理活动'}</p>;
  return (
    <div className="dev-scroll lp-scrollbar-x">
      <table>
        <thead>
          <tr>
            <th>应用 / 窗口标题</th>
            <th>当次分类</th>
            <th>处理结果</th>
            <th>原因与重试</th>
          </tr>
        </thead>
        <tbody>
          {items.slice(0, limit).map((it, i) => (
            <tr key={i}>
              <td>
                {it.started_at && nav ? (
                  <button
                    className="plain sub"
                    title="在数据审核中查看"
                    onClick={() =>
                      nav.pushTarget({
                        targetId: 'activity.home',
                        params: {
                          initialPage: 'review',
                          review: { id: it.activity_id, day: isoToLocalDateKey(it.started_at!) },
                        },
                      })
                    }
                  >
                    {it.app} · {formatLocalClock(it.started_at, { seconds: true })}
                  </button>
                ) : (
                  (it.app ?? '活动已删除')
                )}
                <small className="classify-title" title={it.title ?? ''}>
                  {it.title}
                </small>
              </td>
              <td>{it.label ?? '—'}</td>
              <td className={it.outcome === 'failed' ? 'danger' : ''}>{outcomes[it.outcome]}</td>
              <td>
                {it.error ? (data.reasons[it.error] ?? it.error) : '—'}
                {it.attempts > 0 && (
                  <small>
                    第 {it.attempts} 次 ·{' '}
                    {it.retry_at ? '原定 ' + stamp(it.retry_at) + ' 重试' : '停止重试'}
                  </small>
                )}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      {items.length > limit && (
        <button className="plain sub" onClick={() => more(limit + 50)}>
          显示更多（剩余 {items.length - limit} 条）
        </button>
      )}
    </div>
  );
}

function Calls({ data, errors = false }: { data: Detail; errors?: boolean }) {
  const calls = errors
    ? data.calls.filter(
        (c) => c.error || Object.keys(c.issues ?? {}).length || c.metrics?.errors?.length,
      )
    : data.calls;
  if (!calls.length)
    return <p className="dev-note">{errors ? '没有模型调用异常' : '本次没有调用模型'}</p>;
  return (
    <div className="classify-calls">
      {calls.map((call, i) => {
        const m = call.metrics;
        const issues = Array.from(
          new Set([call.error, ...Object.values(call.issues ?? {})].filter((v): v is string => !!v)),
        );
        const targets = new Set(call.activity_ids);
        const related = data.items.filter((it) => targets.has(it.representative ?? it.activity_id));
        return (
          <details key={i} open={errors}>
            <summary>
              <span>{data.stages[call.stage] ?? call.stage}</span>
              <span>{m?.model ?? '—'}</span>
              <span>{duration(call.duration_ms)}</span>
              <span className={'dev-state ' + (issues.length ? 'dev-denied' : 'dev-success')}>
                {issues.length ? '有异常' : '成功'}
              </span>
            </summary>
            <div className="dev-detail">
              <div>
                服务商 {m?.provider ?? '—'} · {m?.model ?? '—'} · HTTP {m?.status ?? '—'} · 请求{' '}
                {m?.attempts ?? 0} 次 · 重试 {Math.max(0, (m?.attempts ?? 0) - 1)} 次
              </div>
              <div>
                温度 {m?.temperature ?? '默认'} · 输出上限 {m?.max_tokens ?? '—'} · 输入 / 输出 Token{' '}
                {m?.input_tokens ?? '—'} / {m?.output_tokens ?? '—'}
              </div>
              {!!m?.errors?.length && (
                <div>请求异常记录 {m.errors.map((k) => data.reasons[k] ?? k).join(' → ')}</div>
              )}
              {issues.map((code) => (
                <div className="dev-issue" key={code}>
                  {data.reasons[code] ?? code} · {code} {call.location}
                </div>
              ))}
              <div>关联 {related.length} 条活动</div>
              {related.map((it, index) => (
                <div className="classify-linked" key={index}>
                  {it.app ?? '活动已删除'} {it.title} {it.error && (data.reasons[it.error] ?? it.error)}
                </div>
              ))}
            </div>
          </details>
        );
      })}
    </div>
  );
}

function Execution({ id, nav, back }: { id: string; nav?: PageNavContext; back: () => void }) {
  const [tab, setTab] = useState('分类结果');
  const gen = useBackendStatusStore((s) => s.status.connectionGen);
  const query = useQuery({
    queryKey: ['settings', 'classificationDetail', gen, id],
    gcTime: 0,
    retry: false,
    queryFn: () => requestSettings({ kind: 'classificationDetail', data: { id } }),
  });
  const reveal = useMutation({
    mutationFn: (started: string) => requestSettings({ kind: 'revealClassificationTrace', id, started }),
  });
  const data = query.data;
  const r = data?.run;
  return (
    <>
      <div className="dev-trace-actions">
        <button className="plain sub" onClick={back}>
          <ArrowLeft />
          返回执行记录
        </button>
      </div>
      {data && r ? (
        <>
          <Panel title={stamp(r.started_at)} action={<Status run={r} />}>
            <div className="classify-counts">
              <span>{r.trigger === 'manual' ? '手动触发' : '自动触发'}</span>
              <span>
                耗时 <b>{duration(r.duration_ms)}</b>
              </span>
              <span>
                请求 <b>{r.requests} 次</b>
              </span>
              <span>
                {[...new Set(data.calls.map((c) => c.metrics?.model).filter(Boolean))].join(' / ')}
              </span>
              {r.trace && (
                <button className="plain sub" onClick={() => reveal.mutate(r.started_at)}>
                  定位原始轨迹
                </button>
              )}
            </div>
            {reveal.error && <Load error={reveal.error} />}
            <div className="dev-detail">
              <div>
                读取 {r.total} 条 · 过滤 {r.filtered} 条 · 缓存命中 {r.cached} 条 · 去重后 {r.groups} 组
              </div>
              <div>
                应用描述 {data.calls.filter((c) => c.stage === 'describe').length} 次 · 标题分析{' '}
                {data.calls.filter((c) => c.stage === 'analyze').length} 次 · 模型分类{' '}
                {data.calls.filter((c) => ['single', 'long', 'short'].includes(c.stage)).length} 批
              </div>
              <div>
                写入 {r.cached + r.classified} 条 · 失败 {r.failed} 条 · 无法判断 {r.abstained} 条 ·
                等待或跳过 {r.skipped} 条
              </div>
            </div>
            {r.error && (
              <div className="dev-issue">
                {r.error}
                <button className="plain sub" onClick={() => setTab('错误详情')}>
                  查看错误
                </button>
              </div>
            )}
          </Panel>
          <div className="panel">
            <div className="inset">
              <div className="dev-tabs">
                {['分类结果', '模型调用', '错误详情'].map((k) => (
                  <button key={k} aria-pressed={tab === k} onClick={() => setTab(k)}>
                    {k}
                  </button>
                ))}
              </div>
              {tab === '分类结果' ? (
                <Items data={data} nav={nav} />
              ) : tab === '模型调用' ? (
                <Calls data={data} />
              ) : (
                <>
                  <Calls data={data} errors />
                  <Items data={data} nav={nav} errors />
                </>
              )}
            </div>
          </div>
          <p className="dev-note">
            分类名称取自执行时的结果。应用和窗口标题来自当前活动记录，点击应用可前往数据审核。
          </p>
        </>
      ) : (
        <Load error={query.error} />
      )}
    </>
  );
}

export function ClassificationMonitor({ initialRun, nav }: Props) {
  const [selected, open] = useState(initialRun);
  return (
    <>
      <div hidden={!!selected}>
        <History open={open} />
      </div>
      {selected && <Execution id={selected} nav={nav} back={() => open(undefined)} />}
    </>
  );
}
