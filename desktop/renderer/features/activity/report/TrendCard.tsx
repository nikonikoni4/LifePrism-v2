import { useLayoutEffect, useRef, useState } from 'react';
import type { CardProps } from '@renderer/shared/widgets';
import { shortDate, weekLabel } from '@renderer/shared/calendar';
import { formatDuration } from '../data';
import { useReportActivity } from './data';
import { Dot, Empty, useChartState } from './common';
import './charts.css';

const pad = (n: number) => String(n).padStart(2, '0');
const height = 218;
const top = 14;
const left = 40;
const sign = (x: number) => (x < 0 ? -1 : 1);

/**
 * Monotone cubic interpolation along X (Steffen / Fritsch-Carlson, matching d3.curveMonotoneX
 * and Recharts <Line type="monotone" />). Preserves monotonicity on every interval so slopes flow
 * smoothly without flat shelves while never overshooting peaks or dipping below 0.
 */
export function monotonePath(points: readonly { x: number; y: number }[]): string {
  const n = points.length;
  if (n === 0) return '';
  if (n === 1) return `M${points[0]!.x} ${points[0]!.y}`;
  if (n === 2) return `M${points[0]!.x} ${points[0]!.y} L${points[1]!.x} ${points[1]!.y}`;

  const h: number[] = [];
  const s: number[] = [];
  for (let i = 0; i < n - 1; i++) {
    const dx = points[i + 1]!.x - points[i]!.x;
    h.push(dx);
    s.push(dx ? (points[i + 1]!.y - points[i]!.y) / dx : 0);
  }

  const m = new Array<number>(n).fill(0);
  for (let i = 1; i < n - 1; i++) {
    const h0 = h[i - 1]!,
      h1 = h[i]!;
    const s0 = s[i - 1]!,
      s1 = s[i]!;
    const p = (s0 * h1 + s1 * h0) / (h0 + h1);
    m[i] = (sign(s0) + sign(s1)) * Math.min(Math.abs(s0), Math.abs(s1), 0.5 * Math.abs(p)) || 0;
  }
  m[0] = h[0] ? (3 * s[0]! - m[1]!) / 2 : m[1]!;
  m[n - 1] = h[n - 2] ? (3 * s[n - 2]! - m[n - 2]!) / 2 : m[n - 2]!;

  const parts: string[] = [`M${points[0]!.x} ${points[0]!.y}`];
  for (let i = 0; i < n - 1; i++) {
    const dx = h[i]! / 3;
    const p0 = points[i]!;
    const p1 = points[i + 1]!;
    parts.push(
      `C${p0.x + dx} ${p0.y + dx * m[i]!} ${p1.x - dx} ${p1.y - dx * m[i + 1]!} ${p1.x} ${p1.y}`,
    );
  }
  return parts.join(' ');
}

export default function TrendCard(props: CardProps) {
  const result = useReportActivity(props);
  const { series, total } = result;
  const { view, days, today, frame, openDay } = props;
  const hourly = view === 'daily',
    week = view === 'weekly';
  const [hidden, setHidden] = useChartState(props);
  const [hover, setHover] = useState<number>();
  const [selected, select] = useState<number>();
  const host = useRef<HTMLDivElement>(null);
  const [width, setWidth] = useState(540);
  const active = hover ?? selected;
  const loaded = !!total && !result.error && !result.pending;
  useLayoutEffect(() => {
    const el = host.current;
    if (!el) return;
    const measure = () => {
      if (el.clientWidth > 0) setWidth(Math.max(230, el.clientWidth));
    };
    measure();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(measure);
    observer.observe(el);
    return () => observer.disconnect();
  }, [loaded]);
  if (!loaded) return frame({ children: <Empty result={result} label="这段时间没有电脑活动记录" /> });
  const filtered = series.filter((g) => !hidden.includes(g.id));
  const visible = filtered.length ? filtered : series;
  const count = hourly ? 24 : days.length;
  const bottom = height - (week ? 46 : 31);
  const step = (width - left - (week ? 23 : 16)) / (count - 1);
  const x = (i: number) => left + step * i;
  const peak = series.reduce((max, g) => Math.max(max, ...g.points), 0);
  const unit = hourly ? 900 : 3600 * Math.max(1, Math.ceil(peak / (6 * 3600)));
  const ticks = Math.max(hourly ? 4 : 3, Math.ceil(peak / unit));
  const y = (sec: number) => bottom - (sec / (ticks * unit)) * (bottom - top);
  const every = Math.max(1, Math.ceil((hourly ? 22 : 30) / step));
  const indices = Array.from({ length: count }, (_, i) => i);
  const totals = indices.map((i) => series.reduce((n, g) => n + g.points[i]!, 0));
  const future = (i: number) => !hourly && days[i]! > today;
  const validIndices = indices.filter((i) => !future(i));
  const label = (i: number) =>
    hourly ? pad(i) + ':00 – ' + pad(i + 1) + ':00' : shortDate(days[i]!) + ' · ' + weekLabel(days[i]!);
  const choose = (i: number) => {
    if (hourly) select(selected === i ? undefined : i);
    else openDay(days[i]!);
  };
  const toggle = (id: string) => {
    if (!visible.some((g) => g.id === id)) {
      setHidden(hidden.filter((k) => k !== id));
      return;
    }
    if (visible.length > 1)
      setHidden([
        ...new Set([...hidden.filter((k) => filtered.length && series.some((g) => g.id === k)), id]),
      ]);
  };
  // Keep totals and the date action visible even with many long category names.
  const details =
    active === undefined
      ? []
      : visible.length <= 6
        ? visible
        : [...visible].sort((a, b) => b.points[active]! - a.points[active]!).slice(0, 5);
  const hours = Math.floor(total / 3600),
    minutes = Math.floor(total / 60) % 60;
  const dotRadius = step < 14 ? 2.5 : 3.5;
  return frame({
    extra: <span className="rp-meta">{hourly ? '按小时' : '按天'}</span>,
    children: (
      <div className="rp-trend">
        <div className="rp-metrics">
          <span>
            {hours > 0 && (
              <>
                <b>{hours}</b> 小时{' '}
              </>
            )}
            {(minutes > 0 || !hours) &&
              (total < 60 ? (
                <>
                  <b>{Math.floor(total)}</b> 秒
                </>
              ) : (
                <>
                  <b>{minutes}</b> 分
                </>
              ))}
          </span>
          <small>
            {hourly
              ? '全天活跃时长'
              : '日均 ' + formatDuration(total / days.filter((d) => d <= today).length)}
          </small>
        </div>
        <div ref={host} className="rp-plot" onMouseLeave={() => setHover(undefined)}>
          <svg
            role="group"
            aria-label="电脑活动折线图"
            viewBox={'0 0 ' + width + ' ' + height}
            width="100%"
            height={height}
          >
            {Array.from({ length: ticks + 1 }, (_, i) => (
              <g key={i}>
                <line
                  x1={left}
                  x2={width - 15}
                  y1={y(unit * i)}
                  y2={y(unit * i)}
                  stroke="var(--lp-edge)"
                  strokeDasharray="3 3"
                />
                <text x={left - 10} y={y(unit * i) + 4} textAnchor="end">
                  {i ? (hourly ? i * 15 + '分' : (i * unit) / 3600 + 'h') : hourly ? '0' : '0h'}
                </text>
              </g>
            ))}
            {indices.map((i) =>
              week ? (
                <g key={i} opacity={future(i) ? 0.45 : 1}>
                  <text x={x(i)} y={bottom + 21}>
                    {weekLabel(days[i]!)}
                  </text>
                  <text x={x(i)} y={bottom + 38}>
                    {Number(days[i]!.slice(5, 7))}/{Number(days[i]!.slice(8))}
                  </text>
                </g>
              ) : (
                ((i % every === 0 && (every === 1 || count - 1 - i >= every)) || i === count - 1) && (
                  <text key={i} x={x(i)} y={bottom + 22} opacity={future(i) ? 0.45 : 1}>
                    {hourly ? String(i) : i + 1 + '日'}
                  </text>
                )
              ),
            )}
            {active !== undefined && (
              <line
                x1={x(active)}
                x2={x(active)}
                y1={top}
                y2={bottom}
                stroke="var(--lp-dim)"
                strokeOpacity="0.45"
                strokeDasharray="3 3"
              />
            )}
            {visible.map((g) => {
              const pts = validIndices.map((i) => ({ x: x(i), y: y(g.points[i]!) }));
              const path = monotonePath(pts);
              return (
                <g key={g.id} data-category={g.id}>
                  <path
                    d={path}
                    fill="none"
                    stroke={g.color}
                    strokeWidth="2"
                    strokeLinecap="round"
                    strokeLinejoin="round"
                  />
                  {validIndices.map((i) => {
                    const isActive = i === active;
                    return (
                      <g key={i}>
                        {isActive && (
                          <circle
                            cx={x(i)}
                            cy={y(g.points[i]!)}
                            r={8.5}
                            fill={g.color}
                            fillOpacity={0.18}
                          />
                        )}
                        <circle cx={x(i)} cy={y(g.points[i]!)} r={isActive ? 5 : dotRadius} fill={g.color} />
                      </g>
                    );
                  })}
                </g>
              );
            })}
            {indices.map(
              (i) =>
                !future(i) && (
                  <rect
                    key={i}
                    fill="transparent"
                    role="button"
                    tabIndex={0}
                    x={i === 0 ? 0 : x(i) - step / 2}
                    y={0}
                    height={height}
                    width={step + (i === 0 ? left - step / 2 : i === count - 1 ? width - x(i) - step / 2 : 0)}
                    aria-label={
                      (hourly ? '查看' : '进入日回顾 ') + label(i) + '，' + formatDuration(totals[i]!)
                    }
                    onMouseEnter={() => setHover(i)}
                    onFocus={() => setHover(i)}
                    onBlur={() => setHover(undefined)}
                    onClick={() => choose(i)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' || e.key === ' ') {
                        e.preventDefault();
                        choose(i);
                      }
                      if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
                        const neighbor =
                          e.key === 'ArrowRight'
                            ? e.currentTarget.nextElementSibling
                            : e.currentTarget.previousElementSibling;
                        if (neighbor instanceof SVGElement && neighbor.getAttribute('role') === 'button')
                          neighbor.focus();
                      }
                    }}
                  />
                ),
            )}
          </svg>
          {active !== undefined && (
            <div
              role="tooltip"
              className="rp-tip"
              style={
                x(active) < width / 2
                  ? { left: Math.min(x(active) + 10, width - 194) }
                  : { right: Math.min(width - x(active) + 10, width - 194) }
              }
            >
              <strong>{label(active)}</strong>
              {totals[active] || hourly ? (
                <>
                  {details.map((g) => (
                    <div key={g.id}>
                      <Dot color={g.color} />
                      <span>{g.name}</span>
                      <b>{formatDuration(g.points[active]!)}</b>
                    </div>
                  ))}
                  {details.length < visible.length && (
                    <div>另有 {visible.length - details.length} 个分类</div>
                  )}
                  <div>
                    全部活跃<b>{formatDuration(totals[active]!)}</b>
                  </div>
                </>
              ) : (
                '没有电脑活动记录'
              )}
              {!hourly && <small>点击进入日回顾 →</small>}
            </div>
          )}
        </div>
        <div className="rp-keys">
          {series.map((g) => (
            <button
              key={g.id}
              aria-pressed={visible.includes(g)}
              onClick={() => toggle(g.id)}
              disabled={visible.length === 1 && visible.includes(g)}
            >
              <Dot color={g.color} />
              {g.name}
            </button>
          ))}
          {hourly && selected !== undefined ? (
            <button
              className="rp-hint"
              onClick={() => {
                select(undefined);
                setHover(undefined);
              }}
            >
              取消时段选择
            </button>
          ) : (
            <small className="rp-hint">{hourly ? '点选时段查看明细' : '点选日期查看当天'}</small>
          )}
        </div>
      </div>
    ),
  });
}
