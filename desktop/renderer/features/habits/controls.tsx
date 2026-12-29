import {
  Anchor,
  BookOpen,
  Check,
  Circle,
  Flame,
  Footprints,
  Droplet,
  Dumbbell,
  Heart,
  Moon,
  Music,
  PenLine,
  Sun,
  Sprout,
  Languages,
  Flower2,
  Ellipsis,
} from 'lucide-react';
import type { Card, Chain } from '@bridge/habits';
import type { CSSProperties } from 'react';

export const icons = [
  ['散步', Footprints, '#0e845f', '#e1f5eb'],
  ['阅读', BookOpen, '#4064b8', '#e7efff'],
  ['饮水', Droplet, '#1885af', '#def3ff'],
  ['运动', Dumbbell, '#c36e34', '#fff0dc'],
  ['睡眠', Moon, '#7964c4', '#f0ebff'],
  ['日记', PenLine, '#976330', '#faeedb'],
  ['健康', Heart, '#c35566', '#ffeaed'],
  ['晨起', Sun, '#c07d18', '#fff4d8'],
  ['成长', Sprout, '#448240', '#e9f6e3'],
  ['音乐', Music, '#8257b1', '#f4eaff'],
  ['语言', Languages, '#3a789a', '#e2f2fb'],
  ['冥想', Flower2, '#795d9d', '#f0ebff'],
] as const;
export const levels = ['萌芽', '生根', '成长', '稳固', '根深蒂固'];
export const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
export const frequencies = { daily: '每天', workdays: '工作日', weekend: '周末', custom: '自定义' };
export function frequency(h: Card) {
  return frequencies[h.plan.frequency as keyof typeof frequencies] === '自定义'
    ? '周' + h.plan.days.map((d) => weekdays[d - 1]).join('、')
    : frequencies[h.plan.frequency as keyof typeof frequencies];
}
export function Tile({ icon }: { icon: string }) {
  const [, Icon, color, background] = icons.find((i) => i[0] === icon) ?? icons[0];
  return (
    <span className="tile" style={{ color, background }}>
      <Icon size={20} />
    </span>
  );
}
export function Fire({ h }: { h: Card }) {
  return h.challenge.streak ? (
    <span
      className="fire"
      title={h.plan.days.length === 7 ? '连续打卡天数' : '每周一回看上周，达成计划则继续累计'}
    >
      <Flame size={16} />
      {h.challenge.streak} {h.plan.days.length === 7 ? '天' : '次'}
    </span>
  ) : (
    <small>近 7 天 · {h.recent.length} 次</small>
  );
}
export function Meter({ percent }: { percent: number }) {
  return (
    <div className="meter">
      <i style={{ width: Math.min(100, percent) + '%' }} />
    </div>
  );
}
export function Tabs({
  items,
  index,
  select,
}: {
  items: string[];
  index: number;
  select: (i: number) => void;
}) {
  return (
    <div className="tabs">
      {items.map((v, i) => (
        <button key={v} aria-pressed={i === index} onClick={() => select(i)}>
          {v}
        </button>
      ))}
    </div>
  );
}
export type Panel = {
  kind: 'edit' | 'chain' | 'detail' | 'backfill' | 'stats' | 'lesson' | 'pending';
  card?: Card;
  chain?: Chain;
  lesson?: number;
};
export type Open = (panel: Panel) => void;

export function HabitTile({
  h,
  busy,
  open,
  tick,
  cue,
}: {
  h: Card;
  busy: boolean;
  open: Open;
  tick: (h: Card) => void;
  cue: string;
}) {
  const c = h.challenge;
  const detail = () => open({ kind: 'detail', card: h });
  const label = frequency(h);
  return (
    <article
      id={'habit-' + h.id}
      aria-label={h.profile.name}
      className={'habit ' + (h.done ? 'done' : '')}
    >
      <div className="cardtop">
        <button className="identity grow" title={h.profile.name} onClick={detail}>
          <Tile icon={h.profile.icon} />
          <strong className="clip">{h.profile.name}</strong>
        </button>
        <span className="level" title={levels[c.level]}>
          Lv.{c.level}
        </span>
        <button className="icon more" aria-label={'更多操作 · ' + h.profile.name} onClick={detail}>
          <Ellipsis size={17} />
        </button>
      </div>
      <div className="cardmeta">
        <span className="freq" title={label}>
          <span className="clip">
            {h.plan.frequency === 'custom' ? (
              <>
                <span className="freqlong">{label}</span>
                <span className="freqshort">每周 {h.plan.days.length} 次</span>
              </>
            ) : (
              label
            )}
          </span>
        </span>
        <Fire h={h} />
        {cue && (
          <span className="when" title={cue}>
            <Anchor size={13} />
            <span className="clip">{cue}</span>
          </span>
        )}
      </div>
      <div className="cardbottom">
        <button
          className={'cardprogress ' + (c.count >= c.goal ? 'reached' : '')}
          onClick={detail}
          title={'本轮共计划 ' + c.total + ' 次，达到 ' + c.goal + ' 次后期满结算'}
        >
          <span className="cardnumbers">
            <span>
              <span className="roundlabel">本轮 </span>
              <b>{c.count}</b> / {c.total}
            </span>
            <span className="cuttext">{c.count >= c.goal ? '已达标' : c.goal + ' 次达标'}</span>
          </span>
          <span
            className="trackline"
            style={{ '--threshold': (100 * c.goal) / c.total + '%' } as CSSProperties}
          >
            <i style={{ width: Math.min(100, (100 * c.count) / c.total) + '%' }} />
          </span>
        </button>
        <button
          className={'check ' + (h.done ? 'checked' : '')}
          title={h.done ? '撤销今日打卡' : '打卡'}
          disabled={busy}
          onClick={() => tick(h)}
        >
          {h.done ? <Check size={16} /> : <Circle size={16} />}
          {busy ? '保存中' : h.done ? '已打卡' : '打卡'}
        </button>
      </div>
    </article>
  );
}

const tones = ['#eef2ef', '#d4edda', '#a1d8b4', '#61b589', '#24815b'];
export function Heat({
  heat,
  select,
}: {
  heat: Record<string, number>;
  select: (date: string) => void;
}) {
  const dates = Object.keys(heat).sort();
  return (
    <>
      <div className="heat">
        {dates.map((_, i) => {
          const day = dates[(i % 12) * 7 + Math.floor(i / 12)]!;
          const n = heat[day] ?? 0;
          const label = day + ' · ' + n + ' 项';
          return (
            <button
              key={day}
              className={i === 83 ? 'last' : ''}
              tabIndex={i === 83 ? 0 : -1}
              title={label}
              aria-label={label}
              style={{ background: tones[Math.min(4, Math.ceil(n / 2))] }}
              onClick={() => select(day)}
              onKeyDown={(e) => {
                const move: Record<string, number> = {
                  ArrowLeft: -1,
                  ArrowRight: 1,
                  ArrowUp: -12,
                  ArrowDown: 12,
                };
                const delta = move[e.key];
                if (delta) {
                  e.preventDefault();
                  const el = e.currentTarget.parentElement?.children[i + delta];
                  if (el instanceof HTMLElement) el.focus();
                }
              }}
            />
          );
        })}
      </div>
      <div className="between">
        <small>
          {dates[0]?.slice(5)} – {dates.at(-1)?.slice(5)}
        </small>
        <div className="legend">
          少{' '}
          {tones.map((t) => (
            <i key={t} style={{ background: t }} />
          ))}{' '}
          多
        </div>
      </div>
    </>
  );
}
