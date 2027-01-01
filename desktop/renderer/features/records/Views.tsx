import { Sparkline } from './Sparkline';
import { useMemo, useState, type CSSProperties } from 'react';
import {
  BookOpen,
  Camera,
  Coffee,
  ChevronRight,
  Footprints,
  Heart,
  Leaf,
  NotebookPen,
  Scale,
  Wallet,
  type LucideIcon,
} from 'lucide-react';
import type { RecordTypeDto } from '@bridge/types';
import { MediaStrip } from '@renderer/features/media';
import { shellAdapter } from '@renderer/platform/windowAdapter';
import { SafeMarkdown } from '@renderer/shared/markdown/SafeMarkdown';
import { localTime, series, type Aggregation, type Item } from './model';

export const icons: Record<string, LucideIcon> = {
  NotebookPen,
  BookOpen,
  Footprints,
  Coffee,
  Scale,
  Heart,
  Wallet,
  Camera,
  Leaf,
};
export function Badge({ type }: { type: RecordTypeDto }) {
  const Icon = Object.hasOwn(icons, type.icon) ? (icons[type.icon] ?? NotebookPen) : NotebookPen;
  return (
    <span className="cr-badge" style={{ color: type.color }}>
      <Icon size={18} />
      <span>{type.name}</span>
      {type.source_kind === 'external' && <small>外部导入 · 只读</small>}
    </span>
  );
}
type ViewProps = { items: Item[]; open: (item: Item) => void };

function excerpt(value: string | number | undefined) {
  if (typeof value !== 'string') return value ?? '—';
  const text = value.slice(0, 160).replace(/\s+/g, ' ').trim();
  return value.length > 160 ? text + '…' : text;
}

function Card({
  item,
  open,
  history,
}: {
  item: Item;
  open: ViewProps['open'];
  history: Map<string, number[]>;
}) {
  const { entry, type, media } = item;
  const fields = type.fields
    .filter((f) => Object.hasOwn(entry.fields, f.field_key))
    .sort((a, b) => Number(b.highlight) - Number(a.highlight));
  const visual = media.filter((m) => m.media_kind === 'image' || m.media_kind === 'video');
  const audio = media.filter((m) => !visual.includes(m));
  const strip = (items: typeof media) =>
    items.length > 0 && (
      <MediaStrip
        ownerType="custom_record"
        ownerId={entry.id}
        editable={false}
        preloadedItems={items}
        compact
      />
    );
  const metrics = !visual.length && fields.some((f) => f.highlight && f.kind !== 'text');
  const attributes = fields.length > 0 && (
    <div className={'cr-attributes' + (metrics ? ' metrics' : '')}>
      {fields.map((f) => (
        <div
          key={f.field_key}
          className={
            f.highlight
              ? f.kind === 'text'
                ? 'emphasis label'
                : 'emphasis'
              : metrics
                ? 'metrics-extra'
                : ''
          }
        >
          <span>
            {f.display_name}
            {!f.active ? ' (已停用)' : ''}
          </span>
          <strong className={f.kind === 'text' ? 'cr-short-text' : undefined}>
            {excerpt(entry.fields[f.field_key])}
          </strong>
          {f.unit}
        </div>
      ))}
    </div>
  );
  return (
    <article
      className="cr-card"
      onClick={(e) => {
        if (
          !(e.target as HTMLElement).closest('button,a,audio,video,section') &&
          !window.getSelection()?.toString()
        )
          open(item);
      }}
    >
      <div className="cr-cardtop">
        <Badge type={type} />
        <time>{localTime(new Date(entry.occurred_at)).slice(11)}</time>
        <button aria-label={'打开' + type.name + '记录'} onClick={() => open(item)}>
          <ChevronRight size={18} />
        </button>
      </div>
      {strip(visual)}
      {metrics && attributes}
      {entry.content_md.trim() && (
        <SafeMarkdown
          className="cr-prose cr-summary"
          content={entry.content_md.slice(0, 500)}
          onOpenLink={(url) => void shellAdapter.openExternalSafe(url)}
        />
      )}
      {!metrics && attributes}
      {history.has(entry.id) && <Sparkline values={history.get(entry.id)!} color={type.color} />}
      {strip(audio)}
      {entry.value_snapshot && (
        <p className="cr-value">
          <Leaf size={14} />
          {entry.value_snapshot}
        </p>
      )}
    </article>
  );
}

function dayHeading(day: string) {
  const date = new Date(day + 'T12:00');
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  const today = localTime(new Date()).slice(0, 10);
  const label = day === today ? '今天' : day === localTime(yesterday).slice(0, 10) ? '昨天' : '';
  const formatted = date.toLocaleDateString('zh-CN', {
    year: day.slice(0, 4) === today.slice(0, 4) ? undefined : 'numeric',
    month: 'long',
    day: 'numeric',
  });
  return (
    <h2 className="cr-day">
      {label || formatted}
      <time>
        {label && formatted + '　'}
        {date.toLocaleDateString('zh-CN', { weekday: 'long' })}
      </time>
    </h2>
  );
}

export function Feed({ items, open }: ViewProps) {
  const [limit, setLimit] = useState(40);
  const groups = new Map<string, Item[]>();
  for (const item of items.slice(0, limit)) {
    const day = localTime(new Date(item.entry.occurred_at)).slice(0, 10);
    if (!groups.has(day)) groups.set(day, []);
    groups.get(day)?.push(item);
  }
  const isVisual = (item: Item) =>
    item.media.some((m) => ['image', 'video'].includes(m.media_kind));
  const history = new Map<string, number[]>();
  const recent = new Map<string, number[]>();
  const chronological =
    items.length > 1 && items[0]!.entry.occurred_at > items.at(-1)!.entry.occurred_at
      ? [...items].reverse()
      : items;
  const visible = new Set(items.slice(0, limit));
  for (const item of chronological) {
    const { entry, type } = item;
    if (type.fields.length !== 1 || type.fields[0]?.kind === 'text') continue;
    const value = entry.fields[type.fields[0]!.field_key];
    if (typeof value !== 'number') continue;
    const values = [...(recent.get(type.id) ?? []).slice(-6), value];
    recent.set(type.id, values);
    if (visible.has(item) && !entry.content_md && !item.media.length) history.set(entry.id, values);
  }
  const card = (item: Item) => (
    <Card key={item.entry.id} item={item} open={open} history={history} />
  );
  return (
    <>
      {[...groups].map(([day, rows]) => {
        const cells = [];
        for (let i = 0; i < rows.length; i++) {
          const item = rows[i]!,
            second = rows[i + 1],
            third = rows[i + 2];
          cells.push(card(item));
          if (
            cells.length % 2 &&
            isVisual(item) &&
            second &&
            third &&
            !isVisual(second) &&
            !isVisual(third)
          ) {
            cells.push(
              <div className="cr-stack" key={'stack' + second.entry.id}>
                {card(second)}
                {card(third)}
              </div>,
            );
            i += 2;
          }
        }
        return (
          <div key={day}>
            {dayHeading(day)}
            <div className="cr-grid">{cells}</div>
          </div>
        );
      })}
      {items.length > limit && (
        <button className="cr-tool cr-more" onClick={() => setLimit(limit + 40)}>
          加载更多
        </button>
      )}
    </>
  );
}

export function RecordsTable({ items, open, selected }: ViewProps & { selected?: RecordTypeDto }) {
  const fields = selected?.fields.filter(
    (f) => f.active || items.some((i) => f.field_key in i.entry.fields),
  );
  return (
    <div className="cr-table lp-scrollbar-x">
      <table className={fields ? undefined : 'cr-table-summary'}>
        <thead>
          <tr>
            <th>发生时间</th>
            <th>类型</th>
            {fields ? (
              fields.map((f) => (
                <th key={f.field_key}>
                  {f.display_name} {f.unit}
                </th>
              ))
            ) : (
              <th>字段</th>
            )}
            <th>正文 / 转写</th>
          </tr>
        </thead>
        <tbody>
          {items.map((item) => {
            const { entry, type, media } = item;
            return (
              <tr key={entry.id} onClick={() => open(item)}>
                <td>
                  <button
                    type="button"
                    aria-label={`打开${type.name}记录，${localTime(new Date(entry.occurred_at)).replace('T', ' ')}`}
                  >
                    {localTime(new Date(entry.occurred_at)).replace('T', ' ')}
                  </button>
                </td>
                <td>
                  <Badge type={type} />
                </td>
                {fields ? (
                  fields.map((f) => <td key={f.field_key}>{excerpt(entry.fields[f.field_key])}</td>)
                ) : (
                  <td>
                    {type.fields
                      .filter((f) => f.field_key in entry.fields)
                      .map(
                        (f) => f.display_name + ' ' + excerpt(entry.fields[f.field_key]) + f.unit,
                      )
                      .join(' · ') || '—'}
                  </td>
                )}
                <td>
                  {excerpt(
                    entry.content_md ||
                      media.find((m) => m.transcript_text)?.transcript_text ||
                      '—',
                  )}
                </td>
              </tr>
            );
          })}
        </tbody>
      </table>
    </div>
  );
}

const metric = (value: number) => value.toLocaleString('zh-CN', { maximumFractionDigits: 4 });

function TrendPlot({
  points, name, unit, color,
}: {
  points: ReturnType<typeof series>;
  name: string;
  unit: string;
  color: string;
}) {
  const [cursor, setCursor] = useState<number>();
  const last = points.length - 1;
  const index = Math.min(cursor ?? last, last);
  const point = points[index]!;
  const value = (metric(point.value) + ' ' + unit).trim();
  const { coords, line, ticks, min, max } = useMemo(() => {
    const min = points.reduce((n, p) => Math.min(n, p.value), Infinity);
    const max = points.reduce((n, p) => Math.max(n, p.value), -Infinity);
    const coords = points.map((p, i) => ({
      x: (100 * i) / (last || 1),
      y: min === max ? 50 : (100 * (max - p.value)) / (max - min),
    }));
    const ticks = (min === max ? [50] : [0, 25, 50, 75, 100]).map((y) => {
      const n = max - ((max - min) * y) / 100;
      const text = metric(n);
      return { y, label: text.length <= 8 ? text : n.toExponential(2) };
    });
    return { min, max, coords, ticks, line: coords.map(({ x, y }) => x + ',' + y).join(' ') };
  }, [last, points]);

  return (
    <figure className="cr-plot-body" aria-label={name + '趋势图'}>
      <figcaption>
        <strong>{value}</strong>
        <time>{point.time}</time>
      </figcaption>
      {last > 0 && (
        <>
          <div className="cr-graph">
            <div className="cr-ticks" aria-hidden="true">
              {ticks.map((tick) => <span key={tick.y}>{tick.label}</span>)}
            </div>
            <div className="cr-curve" style={{ '--series-color': color } as CSSProperties}>
              <svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
                {ticks.map(({ y }) => (
                  <line key={y} x1={0} y1={y} x2={100} y2={y} stroke="#e4e4de" vectorEffect="non-scaling-stroke" />
                ))}
                <polyline points={line} stroke="currentColor" strokeWidth={2.25} fill="none" vectorEffect="non-scaling-stroke" />
              </svg>
              {last < 40 && coords.map((p, i) => (
                <i key={i} style={{ left: p.x + '%', top: p.y + '%' }} />
              ))}
              <i className="cr-current" style={{ left: coords[index]!.x + '%', top: coords[index]!.y + '%' }} />
              <input
                type="range"
                min={1}
                max={points.length}
                value={index + 1}
                aria-label={'查看' + name + '数据点'}
                aria-valuetext={point.time + ' · ' + value}
                onChange={(e) => setCursor(e.currentTarget.valueAsNumber - 1)}
                onMouseMove={(e) => {
                  const box = e.currentTarget.getBoundingClientRect();
                  const ratio = (e.clientX - box.left - 8) / Math.max(1, box.width - 16);
                  setCursor(Math.round(Math.max(0, Math.min(1, ratio)) * last));
                }}
              />
            </div>
            <div className="cr-ends">
              <span>{points[0]!.time}</span>
              <span>{points[last]!.time}</span>
            </div>
          </div>
          <p>
            {points.length} 个数据点
            {min !== max && <> · 最低 {metric(min)} {unit} · 最高 {metric(max)} {unit}</>}
          </p>
        </>
      )}
    </figure>
  );
}

export function Trends({ items, types, external }: { items: Item[]; types: RecordTypeDto[]; external: boolean }) {
  const [typeId, pick] = useState('');
  const [key, setKey] = useState('');
  const [mode, aggregate] = useState<Aggregation>('points');
  const numeric = types.filter((t) => t.fields.some((f) => f.kind !== 'text'));
  // Prefer a populated series on first visit. An explicit choice always wins, even when empty.
  const populated = new Map<string, Set<string>>();
  for (const { entry, type } of items) {
    const keys = populated.get(type.id) ?? new Set<string>();
    for (const [id, value] of Object.entries(entry.fields)) {
      if (typeof value === 'number') keys.add(id);
    }
    populated.set(type.id, keys);
  }
  const type = numeric.find((t) => t.id === typeId)
    ?? numeric.find((t) => t.fields.some((f) => f.kind !== 'text' && populated.get(t.id)?.has(f.field_key)))
    ?? numeric[0];
  if (!type) return (
    <div className="cr-empty">
      {external ? '外部记录中暂无可绘制趋势的数值' : '在「管理类型」添加数字字段后可查看趋势'}
    </div>
  );
  const fields = type.fields.filter((f) => f.kind !== 'text');
  const field = fields.find((f) => f.field_key === key)
    ?? fields.find((f) => populated.get(type.id)?.has(f.field_key))
    ?? fields[0]!;
  const points = series(
    items.filter((item) => item.type.id === type.id),
    field.field_key,
    mode,
  );
  return (
    <div className="cr-plot">
      <div className="cr-plot-options">
        {numeric.length === 1 ? <strong>{type.name}</strong> : (
          <select
            aria-label="统计类型"
            value={type.id}
            onChange={(e) => {
              pick(e.target.value);
              setKey('');
            }}
          >
            {numeric.map((t) => <option value={t.id} key={t.id}>{t.name}</option>)}
          </select>
        )}
        {fields.length === 1 ? <span>{field.display_name}</span> : (
          <select aria-label="统计字段" value={field.field_key} onChange={(e) => setKey(e.target.value)}>
            {fields.map((f) => (
              <option key={f.field_key} value={f.field_key}>
                {f.display_name}{f.unit && '（' + f.unit + '）'}
              </option>
            ))}
          </select>
        )}
        <select
          aria-label="聚合方式"
          value={mode}
          onChange={(e) => aggregate(e.target.value as Aggregation)}
        >
          <option value="points">按数据点</option>
          <option value="mean">按天平均</option>
          <option value="sum">按天求和</option>
        </select>
      </div>
      {points.length === 0 ? (
        <div className="cr-empty">当前筛选范围内没有这个字段的数值。</div>
      ) : (
        <TrendPlot
          key={JSON.stringify([type.id, field.field_key, mode, points[0]!.time, points.length])}
          points={points}
          name={field.display_name}
          unit={field.unit}
          color={type.color}
        />
      )}
    </div>
  );
}
