import { useCallback, useMemo } from 'react';
import { ChevronRight, CornerUpLeft, RotateCcw, ArrowLeft } from 'lucide-react';
import type { CardProps } from '@renderer/shared/widgets';
import { formatDuration } from '../data';
import { Sunburst, type SunburstNode } from '../Sunburst';
import { useReportActivity, type Slice } from './data';
import { Dot, Empty, useChartState } from './common';
import './charts.css';

const pct = (part: number, n: number) => ((100 * part) / n).toFixed(1) + '%';

function buildSunburst(items: readonly Slice[], prefix: readonly string[]) {
  const paths = new Map<string, string[]>();
  function visit(list: readonly Slice[], base: readonly string[]): SunburstNode[] {
    return list.map((node) => {
      const next = [...base, node.id];
      const key = next.join('\0');
      paths.set(key, next);
      return {
        id: key,
        name: node.name,
        color: node.color,
        seconds: node.seconds,
        children: node.children.length ? visit(node.children, next) : undefined,
      };
    });
  }
  return { nodes: visit(items, prefix), paths };
}

export default function DistributionCard(props: CardProps) {
  const result = useReportActivity(props);
  const { series, total } = result;
  const [path, setPath] = useChartState(props);

  const resolved = useMemo(() => {
    let current: Slice = { id: 'root', name: '总活跃', seconds: total, children: series, color: '' };
    const branch: string[] = [];
    const names: string[] = [];
    for (const id of path) {
      const option: Slice | undefined = current.children.find((n) => n.id === id);
      if (!option?.children.length) break;
      current = option;
      branch.push(id);
      names.push(option.name);
    }
    const { nodes, paths } = buildSunburst(current.children, branch);
    return { current, branch, names, nodes, paths };
  }, [series, total, path]);

  const { current, branch, names, nodes, paths } = resolved;
  const level = branch.length;
  const up = useCallback(() => setPath(branch.slice(0, -1)), [branch, setPath]);
  const handleChartClick = useCallback(
    (id: string | null) => {
      if (!id) {
        if (level > 0) up();
        return;
      }
      const next = paths.get(id);
      if (next) setPath(next);
    },
    [level, paths, setPath, up],
  );

  if (!total || result.error || result.pending) return props.frame({ children: <Empty result={result} label="暂无可统计的活动时长" /> });

  const coreTime =
    current.seconds < 60
      ? Math.floor(current.seconds) + '秒'
      : Math.floor(current.seconds / 3600) +
        ':' +
        String(Math.floor(current.seconds / 60) % 60).padStart(2, '0');

  return props.frame({
    extra: level > 0 && (
      <button className="lp-ghost" onClick={() => setPath([])}>
        <RotateCcw size={14} />
        全部分类
      </button>
    ),
    children: (
      <>
        <div className="rp-distribution">
          <div
            className="rp-ring"
            role="img"
            aria-label="活跃时长旭日图"
            data-colors={current.children.map((node) => node.color).join(',')}
          >
            <div className="rp-ring-chart">
              <Sunburst groups={nodes} focus={null} onClick={handleChartClick} compact />
            </div>
            {level ? (
              <button
                className="rp-core"
                aria-label="返回上一级分类"
                title={'返回上一级（' + current.name + ' · ' + formatDuration(current.seconds) + '）'}
                onClick={up}
              >
                <CornerUpLeft size={16} />
              </button>
            ) : (
              <span className="rp-core" title={current.name + ' · ' + formatDuration(current.seconds)}>
                {coreTime}
              </span>
            )}
          </div>
          <div className="rp-legend">
            {current.children.map((node) => {
              const line = (
                <>
                  <Dot color={node.color} />
                  <b title={node.name}>{node.name}</b>
                  <span>{pct(node.seconds, current.seconds)}</span>
                  {!!node.children.length && <ChevronRight size={13} />}
                  <small>{formatDuration(node.seconds)}</small>
                </>
              );
              return node.children.length ? (
                <button
                  key={node.id}
                  className="rp-breakdown"
                  onClick={() => setPath([...branch, node.id])}
                  aria-label={'展开' + node.name}
                >
                  {line}
                </button>
              ) : (
                <div className="rp-breakdown" key={node.id}>
                  {line}
                </div>
              );
            })}
          </div>
        </div>
        <div className="rp-caption">
          {level ? (
            <>
              <button onClick={up}>
                <ArrowLeft size={14} />
                上一级
              </button>
              <span>
                {names.join(' / ')} · {formatDuration(current.seconds)} · 占全部 {pct(current.seconds, total)}
              </span>
            </>
          ) : (
            <>
              主分类
              <ChevronRight size={13} />
              子分类
              <ChevronRight size={13} />
              应用
            </>
          )}
        </div>
      </>
    ),
  });
}
