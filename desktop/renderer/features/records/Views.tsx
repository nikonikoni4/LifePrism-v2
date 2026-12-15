import { useState } from 'react';
import {
  BookOpen,
  Camera,
  Coffee,
  Ellipsis,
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
    </span>
  );
}
type ViewProps = { items: Item[]; open: (item: Item) => void };

function excerpt(value: string | number | undefined) {
  if (typeof value !== 'string') return value ?? '—';
  const text = value.slice(0, 160).replace(/\s+/g, ' ').trim();
  return value.length > 160 ? text + '…' : text;
}

function Sparkline({ values, color }: { values: number[]; color: string }) {
  if (values.length < 2) return null;
  const min = Math.min(...values),
    max = Math.max(...values);
  const points = values.map((value, i) => [
    3 + (i * 394) / (values.length - 1),
    max === min ? 36 : 64 - ((value - min) * 56) / (max - min),
  ]);
  const delta = values.at(-1)! - values.at(-2)!;
  return (
    <div className="cr-trend">
      最近 {values.length} 次 ·{' '}
      {delta === 0
        ? '与上次持平'
        : '较上次' + (delta > 0 ? '增加 ' : '下降 ') + Number(Math.abs(delta).toPrecision(5))}
      <svg aria-label="近期趋势" viewBox="0 0 400 72" preserveAspectRatio="none">
        <path d="M3 8H397 M3 36H397 M3 64H397" stroke="#e9e8e4" strokeDasharray="4 4" />
        <polyline
          points={points.map((p) => p.join(',')).join(' ')}
          fill="none"
          stroke={color}
          strokeWidth="2"
        />
        <circle cx="397" cy={points.at(-1)![1]} r="3" fill={color} />
      </svg>
    </div>
  );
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
          <Ellipsis size={20} />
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
    <div className="cr-table">
      <table>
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
                  <button>{localTime(new Date(entry.occurred_at)).replace('T', ' ')}</button>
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

export function Trends({ items, types }: { items: Item[]; types: RecordTypeDto[] }) {
  const [typeId, pick] = useState('');
  const [key, setKey] = useState('');
  const [mode, aggregate] = useState<Aggregation>('points');
  const numeric = types.filter((t) => t.fields.some((f) => f.kind !== 'text'));
  const type = numeric.find((t) => t.id === typeId) ?? numeric[0];
  if (!type) return <div className="cr-empty">添加整数或浮点数字段后，即可查看趋势。</div>;
  const fields = type.fields.filter((f) => f.kind !== 'text');
  const field = fields.find((f) => f.field_key === key) ?? fields[0]!;
  const points = series(
    items.filter((item) => item.type.id === type.id),
    field.field_key,
    mode,
  );
  const min = points.reduce((n, p) => Math.min(n, p.value), Infinity);
  const max = points.reduce((n, p) => Math.max(n, p.value), -Infinity);
  const coords = points.map((p, i) => ({
    x: points.length === 1 ? 400 : 65 + (i * 700) / (points.length - 1),
    y: min === max ? 146 : 258 - (220 * (p.value - min)) / (max - min),
  }));
  const fmt = (v: number) => v.toLocaleString('zh-CN', { maximumFractionDigits: 4 });
  return (
    <div className="cr-plot">
      <div className="cr-row">
        <select
          aria-label="统计类型"
          value={type.id}
          onChange={(e) => {
            pick(e.target.value);
            setKey('');
          }}
        >
          {numeric.map((t) => (
            <option value={t.id} key={t.id}>
              {t.name}
            </option>
          ))}
        </select>
        <select
          aria-label="统计字段"
          value={field.field_key}
          onChange={(e) => setKey(e.target.value)}
        >
          {fields.map((f) => (
            <option key={f.field_key} value={f.field_key}>
              {f.display_name} {f.unit}
            </option>
          ))}
        </select>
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
        <>
          <svg viewBox="0 0 800 310" role="img" aria-label={field.display_name + '趋势图'}>
            {[0, 1, 2, 3, 4].map((i) => (
              <g key={i}>
                <path d={'M65 ' + (38 + i * 55) + 'h700'} stroke="#e4e4de" />
                {(min !== max || i === 2) && (
                  <text x="58" textAnchor="end" y={43 + i * 55}>
                    {fmt(max - (i * (max - min)) / 4)}
                  </text>
                )}
              </g>
            ))}
            <polyline
              points={coords.map((p) => p.x + ',' + p.y).join(' ')}
              stroke={type.color}
              strokeWidth="2.5"
              fill="none"
            />
            {coords.map((p, i) => (
              <circle key={i} cx={p.x} cy={p.y} r="4" fill={type.color}>
                <title>
                  {points[i]!.time} · {fmt(points[i]!.value)} {field.unit}
                </title>
              </circle>
            ))}
            <text x="65" y="289">
              {points[0]!.time}
            </text>
            {points.length > 1 && (
              <text x="765" textAnchor="end" y="289">
                {points.at(-1)!.time}
              </text>
            )}
          </svg>
          <p>
            {points.length} 个数据点 · 最低 {fmt(min)} {field.unit} · 最高 {fmt(max)} {field.unit}
          </p>
        </>
      )}
    </div>
  );
}
