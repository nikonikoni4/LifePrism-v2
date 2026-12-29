import { useState, useEffect, useRef, type ReactNode } from 'react';
import { ArrowUp, ArrowDown, X, Waypoints, Sprout, Clock3 } from 'lucide-react';
import type { Card, HabitInput, Snapshot } from '@bridge/habits';
import { valuesApi } from '@renderer/features/values';
import { commitmentsApi } from '@renderer/features/commitments';
import {
  levels,
  weekdays,
  icons,
  frequencies,
  frequency,
  Fire,
  Meter,
  Tile,
  type Panel,
  type Open,
} from './controls';

export const lessons = [
  [
    '习惯堆叠',
    Waypoints,
    '用每天都会发生的事，提醒自己做一个新动作。',
    '吃完午饭 → 散步 15 分钟 → 阅读 10 页',
    '稳定的情境可以成为行动线索。先找一件已经顺手在做的事，第一次只接一个动作。锚点本身不用打卡，后续步骤也可以独立完成。',
  ],
  [
    '最小行动',
    Sprout,
    '给精力不足的日子留一个容易开始的动作。',
    '先翻开书读一页，再决定要不要读完十页。',
    '把第一步写得足够具体，下次就可以直接照做。完成打卡仍以自己设定的习惯目标为准。',
  ],
  [
    '明确触发条件',
    Clock3,
    '把「有空就做」改成一个能辨认的时刻或场景。',
    '在每天第一杯咖啡冲好后，听一段英语。',
    '提前约定何时行动，可以减少临时决定。选择一个和目标经常同时出现的场景。加入链条后，优先显示链条的提示。',
  ],
] as const;

interface Props {
  panel: Panel;
  current: Snapshot;
  open: Open;
  close: () => void;
  busy: string[];
  error: string;
  write: (input: HabitInput, base: Snapshot) => Promise<void>;
}
const empty = { name: '', icon: '散步', cue: '', minimum: '', motivation: '' };
type Frequency = keyof typeof frequencies;
function habitLabel(h: Card) {
  return (
    h.profile.name +
    (h.challenge.status === 'paused'
      ? '（已暂停）'
      : h.challenge.status === 'pending'
        ? '（待处理）'
        : '')
  );
}
export function HabitsDialog({ panel, current, open, close, busy, error, write }: Props) {
  const { kind, card, chain } = panel;
  const [base, setBase] = useState(current);
  const [id, setId] = useState(
    card?.id ??
      chain?.id ??
      (kind === 'backfill' ? current.cards.find((v) => v.eligible.length)?.id : undefined),
  );
  const h = base.cards.find((v) => v.id === id);
  const c = base.chains.find((v) => v.id === id);
  const fresh = current.cards.find((v) => v.id === id);
  const freshChain = current.chains.find((v) => v.id === id);
  const revision = h?.revision ?? c?.revision;
  const obsolete =
    base.today !== current.today ||
    base.instance_id !== current.instance_id ||
    revision !== (fresh?.revision ?? freshChain?.revision);
  const [profile, setProfile] = useState(h?.profile ?? empty);
  const [level, setLevel] = useState(h?.challenge.level ?? 0);
  const [freq, setFreq] = useState<Frequency>((h?.plan.frequency ?? 'daily') as Frequency);
  const [days, setDays] = useState(h?.plan.days ?? [1, 3, 5]);
  const [dates, setDates] = useState<string[]>([]);
  const [name, setName] = useState(chain?.name ?? '');
  const [anchor, setAnchor] = useState(chain?.anchor ?? '');
  const [reminder, setReminder] = useState(chain?.reminder ?? '');
  const [steps, setSteps] = useState(chain?.steps ?? []);
  const [options, setOptions] = useState<string[]>([]);
  const [dirty, setDirty] = useState(false);
  const dialog = useRef<HTMLDialogElement>(null);
  const saving = busy.includes(id ?? 'new');
  const disabled = saving || obsolete;
  const confirmLeave = () => !saving && (!dirty || window.confirm('放弃未保存的修改？'));
  function leave() {
    if (confirmLeave()) close();
  }
  useEffect(() => {
    const el = dialog.current!;
    el.showModal();
    return () => el.close();
  }, []);
  useEffect(() => {
    function guard(e: Event) {
      if (saving || (dirty && !window.confirm('放弃未保存的修改？'))) e.preventDefault();
    }
    window.addEventListener('lifeprism-before-navigation', guard);
    return () => window.removeEventListener('lifeprism-before-navigation', guard);
  }, [dirty, saving]);
  useEffect(() => {
    if (kind !== 'edit') return;
    void Promise.all([
      valuesApi
        .getUniverse()
        .then((u) => u.values.map((v) => v.keyword))
        .catch(() => []),
      commitmentsApi
        .list()
        .then((u) => u.items.map((v) => v.content))
        .catch(() => []),
    ]).then(([a, b]) => setOptions([...new Set([...a, ...b])]));
  }, [kind]);
  const submit = (x: HabitInput) => {
    if (!disabled) void write({ ...x, id, revision }, base);
  };
  let title = '',
    body: ReactNode = null,
    actions: ReactNode = null;
  if (kind === 'edit') {
    title = h ? '编辑习惯' : '新建习惯';
    const n = freq === 'custom' ? days.length : { daily: 7, workdays: 5, weekend: 2 }[freq];
    const weeks = base.weeks[level] ?? 0;
    const goal = base.thresholds[level]?.[n - 1];
    const changed =
      h &&
      (h.challenge.level !== level ||
        h.plan.frequency !== freq ||
        (freq === 'custom' && days.join() !== h.plan.days.join()));
    const field = (key: keyof typeof profile, label: string, placeholder: string, maxLength = 200) => (
      <label className="field">
        <b className="lbl">{label}</b>
        <input
          value={profile[key]}
          placeholder={placeholder}
          list={key === 'motivation' ? 'habit-options' : undefined}
          maxLength={maxLength}
          onChange={(e) => setProfile({ ...profile, [key]: e.target.value })}
        />
      </label>
    );
    body = (
      <>
        {field('name', '习惯名称', '例如，午饭后散步 15 分钟', 80)}
        <div className="colorpick">
          {icons.map(([icon]) => (
            <button
              data-edit
              key={icon}
              title={icon}
              aria-pressed={profile.icon === icon}
              onClick={() => setProfile({ ...profile, icon })}
            >
              <Tile icon={icon} />
            </button>
          ))}
        </div>
        <div className="field">
          <b>频率</b>
          <div className="choice">
            {(Object.keys(frequencies) as Frequency[]).map((k) => (
              <button data-edit key={k} aria-pressed={freq === k} onClick={() => setFreq(k)}>
                {frequencies[k]}
              </button>
            ))}
          </div>
          {freq === 'custom' && (
            <div className="choice">
              {weekdays.map((v, i) => (
                <button
                  key={v}
                  data-edit
                  aria-pressed={days.includes(i + 1)}
                  onClick={() =>
                    setDays(
                      days.includes(i + 1) ? days.filter((d) => d !== i + 1) : [...days, i + 1].sort(),
                    )
                  }
                >
                  {v}
                </button>
              ))}
            </div>
          )}
        </div>
        <div className="field">
          <b>{h ? '当前' : '起始'}等级</b>
          <div className="choice">
            {levels.map((v, i) => (
              <button key={v} data-edit aria-pressed={level === i} onClick={() => setLevel(i)}>
                Lv.{i} {v}
              </button>
            ))}
          </div>
        </div>
        <div className="preview">
          {n
            ? weeks +
              ' 周内计划 ' +
              weeks * n +
              ' 次，完成 ' +
              goal +
              ' 次达标（85% 向上取整）。期满后' +
              (level === 4 ? '维持等级。' : '升到 Lv.' + (level + 1) + '。')
            : '请至少选择一天'}
        </div>
        {changed && (
          <div className="warning">
            {h.challenge.status === 'paused'
              ? '保存后保持暂停，恢复时使用新计划。'
              : '本轮已完成 ' +
                h.challenge.count +
                ' 次。调整后从今天开启新一轮，' +
                (h.done ? '今日记录计入一次。' : '历史打卡保留。')}
          </div>
        )}
        <div className="two">
          {field('cue', '触发条件', '例如，午饭后')}
          {field('minimum', '最小行动', '例如，先穿上鞋')}
        </div>
        {field('motivation', '价值或承诺（可选）', '选择已有内容或写下自己的理由', 500)}
        <datalist id="habit-options">
          {options.map((x) => (
            <option value={x.slice(0, 500)} key={x} />
          ))}
        </datalist>
      </>
    );
    actions = (
      <button
        className="solid"
        disabled={disabled || !profile.name.trim() || !n}
        onClick={() => {
          if (
            !changed ||
            window.confirm(
              h.challenge.status === 'paused' ? '确认更新暂停中的计划？' : '确认从今天开启新一轮？',
            )
          )
            submit({ action: 'save', profile, level, frequency: freq, days, confirmed: !!changed });
        }}
      >
        保存习惯
      </button>
    );
  } else if (kind === 'chain') {
    title = c ? '编辑链条' : '新建链条';
    const possible = current.cards.filter(
      (v) => v.challenge.status === 'active' && !steps.includes(v.id),
    );
    function move(i: number, offset: number) {
      const copy = steps.slice();
      copy.splice(i, 1);
      copy.splice(i + offset, 0, steps[i]!);
      setSteps(copy);
    }
    body = (
      <>
        <label className="field">
          链条名称
          <input
            maxLength={80}
            value={name}
            onChange={(e) => setName(e.target.value)}
            placeholder="例如，午间习惯"
          />
        </label>
        <div className="two">
          <label className="field">
            稳定锚点
            <input
              maxLength={100}
              value={anchor}
              onChange={(e) => setAnchor(e.target.value)}
              placeholder="例如，吃完午饭"
            />
          </label>
          <label className="field">
            参考时间（可选）
            <input type="time" value={reminder} onChange={(e) => setReminder(e.target.value)} />
          </label>
        </div>
        <p className="helper">锚点无需打卡。步骤可以独立完成，今日只提示有安排的习惯。</p>
        {steps.map((key, i) => {
          const row = current.cards.find((v) => v.id === key);
          return (
            <div key={key} className="steps">
              <span className="grow clip">
                {i + 1} {row ? habitLabel(row) : '已删除'}
              </span>
              <button className="icon" data-edit disabled={!i} title="上移" onClick={() => move(i, -1)}>
                <ArrowUp size={16} />
              </button>
              <button
                className="icon"
                data-edit
                disabled={i === steps.length - 1}
                title="下移"
                onClick={() => move(i, 1)}
              >
                <ArrowDown size={16} />
              </button>
              <button
                className="icon warn"
                data-edit
                title="移除步骤"
                onClick={() => setSteps(steps.filter((s) => s !== key))}
              >
                <X size={16} />
              </button>
            </div>
          );
        })}
        <select
          aria-label="添加步骤"
          value=""
          disabled={!possible.length || steps.length >= 50}
          onChange={(e) => setSteps([...steps, e.target.value])}
        >
          <option disabled value="">
            {possible.length ? '＋ 添加习惯' : '没有其他可选习惯'}
          </option>
          {possible.map((v) => (
            <option key={v.id} value={v.id}>
              {v.profile.name}
            </option>
          ))}
        </select>
        {!steps.length && !possible.length && (
          <button
            className="light"
            onClick={() => {
              if (confirmLeave()) open({ kind: 'edit' });
            }}
          >
            先创建习惯
          </button>
        )}
      </>
    );
    actions = (
      <button
        className="solid"
        disabled={disabled || !steps.length || !anchor.trim() || !name.trim()}
        onClick={() => submit({ action: 'chain', name, anchor, reminder, steps })}
      >
        保存链条
      </button>
    );
  } else if (kind === 'detail' && h) {
    const a = h.challenge;
    const paused = a.status === 'paused';
    title = h.profile.name;
    const affected = base.chains.filter((v) => v.steps.includes(h.id));
    body = (
      <>
        <div className="row">
          <Tile icon={h.profile.icon} />
          <div className="grow">
            Lv.{a.level} · {levels[a.level]} {frequency(h)}
          </div>
          {paused ? '已暂停' : <Fire h={h} />}
        </div>
        {!paused && (
          <div className="detailbox">
            <div className="between">
              <b>
                达标目标 {a.count} / {a.goal} 次
              </b>
              {a.count >= a.goal
                ? '已达标，期满结算'
                : a.status === 'pending'
                  ? '到期待处理'
                  : '还差 ' + (a.goal - a.count) + ' 次'}
            </div>
            <Meter percent={(100 * a.count) / a.goal} />
            <p>
              {a.start} 至 {a.end}（含） · 共计划 {a.total} 次
            </p>
            {a.start !== h.plan.start && (
              <p className="green">
                上轮已达标，{a.level === 4 && h.plan.level === 4 ? '维持' : '当前'} Lv.{a.level}
              </p>
            )}
          </div>
        )}
        <div className="detailitems">
          <span>累计打卡</span>
          <p>{h.lifetime} 次</p>
          <span>触发条件</span>
          <p>{h.profile.cue || '—'}</p>
          <span>最小行动</span>
          <p>{h.profile.minimum || '—'}</p>
          <span>价值或承诺</span>
          <p>{h.profile.motivation || '—'}</p>
          <span>关联链条</span>
          <p>{affected.map((v) => v.name).join('、') || '—'}</p>
          <span>日期时区</span>
          <p>{base.zone}</p>
        </div>
        <div className="row wrap">
          <button className="light" disabled={disabled} onClick={() => open({ kind: 'edit', card: h })}>
            编辑
          </button>
          {!!h.eligible.length && (
            <button
              className="btn"
              disabled={disabled}
              onClick={() => open({ kind: 'backfill', card: h })}
            >
              补签
            </button>
          )}
          <button
            className="btn"
            disabled={disabled}
            onClick={() => {
              if (paused || window.confirm('暂停后保留历史，恢复时开启新一轮。'))
                submit({ action: paused ? 'resume' : 'pause' });
            }}
          >
            {paused ? '恢复' : '暂停'}
          </button>
          <button
            className="textbtn warn"
            disabled={disabled}
            onClick={() => {
              if (
                window.confirm(
                  '永久删除「' +
                    h.profile.name +
                    '」及 ' +
                    h.lifetime +
                    ' 条打卡记录？将从 ' +
                    affected.length +
                    ' 条链条中移除，空链条也会删除。此操作无法撤销。',
                )
              )
                submit({ action: 'delete' });
            }}
          >
            删除习惯
          </button>
        </div>
      </>
    );
    actions =
      a.status === 'pending' ? (
        <button
          className="solid"
          disabled={disabled}
          onClick={() => {
            if (window.confirm('同级重开后今天需单独打卡，不能再补签旧轮。'))
              submit({ action: 'restart' });
          }}
        >
          同级重开
        </button>
      ) : (
        !paused && (
          <button
            className="solid"
            disabled={disabled}
            onClick={() => submit({ action: h.done ? 'undo' : 'check' })}
          >
            {h.done ? '撤销今日打卡' : '今日打卡'}
          </button>
        )
      );
  } else if (kind === 'backfill' && h) {
    title = '补签';
    body = (
      <>
        <select
          aria-label="补签习惯"
          value={h.id}
          onChange={(e) => {
            setId(e.target.value);
            setDates([]);
          }}
        >
          {base.cards
            .filter((v) => v.eligible.length)
            .map((v) => (
              <option key={v.id} value={v.id}>
                {v.profile.name}
              </option>
            ))}
        </select>
        <p className="helper">只补记实际完成的行动。可补签最近六天内属于本轮的漏记日期。</p>
        <div className="daygrid">
          {Object.keys(base.heat)
            .sort()
            .slice(-7)
            .map((day) => (
              <button
                key={day}
                data-edit
                className={'pick ' + (h.recent.includes(day) ? 'pastchecked' : '')}
                disabled={!h.eligible.includes(day)}
                aria-pressed={dates.includes(day)}
                onClick={() =>
                  setDates(dates.includes(day) ? dates.filter((d) => d !== day) : [...dates, day])
                }
              >
                {day.slice(5)}
                <small>
                  {day === base.today
                    ? '今天'
                    : h.recent.includes(day)
                      ? '已打卡'
                      : dates.includes(day)
                        ? '已选'
                        : h.eligible.includes(day)
                          ? '可补'
                          : '—'}
                </small>
              </button>
            ))}
        </div>
        <div className="preview">
          本轮 {h.challenge.count} → {h.challenge.count + dates.length} 次，{h.challenge.goal} 次达标
        </div>
      </>
    );
    actions = (
      <button
        className="solid"
        disabled={disabled || !dates.length}
        onClick={() => submit({ action: 'backfill', dates })}
      >
        补签 {dates.length} 天
      </button>
    );
  } else if (kind === 'stats') {
    title = '近四周完成率';
    body = (
      <>
        {current.trend.map((v, i) => (
          <div key={i} className="weekrow">
            <span>{['三周前', '两周前', '上周', '本周至今'][i]}</span>
            <Meter percent={v ?? 0} />
            <b>{v === null ? '—' : v + '%'}</b>
          </div>
        ))}
        <p className="helper">
          仅计算当前进行中习惯在本轮内的有效日期。每项按实际次数除以计划次数，最高
          100%，再取平均。热力图统计实际打卡次数，含暂停前和计划外记录。
        </p>
      </>
    );
  } else if (kind === 'pending') {
    title = '到期挑战';
    body = current.cards
      .filter((v) => v.challenge.status === 'pending')
      .map((v) => (
        <button key={v.id} className="btn between" onClick={() => open({ kind: 'detail', card: v })}>
          <span className="clip">{v.profile.name}</span>
          {v.challenge.count} / {v.challenge.goal} 次 · 处理
        </button>
      ));
  } else if (kind === 'lesson') {
    const [label, , summary, example, tip] = lessons[panel.lesson ?? 0]!;
    title = label;
    body = (
      <>
        <p>{summary}</p>
        <p className="example">{example}</p>
        <p>{tip}</p>
        {!!panel.lesson &&
          current.cards.map((v) => (
            <button key={v.id} className="light" onClick={() => open({ kind: 'edit', card: v })}>
              <span className="clip">
                为「{v.profile.name}」设置{label}
              </span>
            </button>
          ))}
      </>
    );
    actions = (
      <button className="solid" onClick={() => open({ kind: panel.lesson ? 'edit' : 'chain' })}>
        {panel.lesson ? '新建习惯' : '创建链条'}
      </button>
    );
  }
  return (
    <dialog
      ref={dialog}
      aria-labelledby="habit-dialog-title"
      onCancel={(e) => {
        e.preventDefault();
        leave();
      }}
      onChangeCapture={() => setDirty(true)}
      onClickCapture={(e) => {
        if (e.target instanceof Element && e.target.closest('[data-edit]')) setDirty(true);
      }}
    >
      <div className="dh">
        <h2 id="habit-dialog-title">{title}</h2>
        <button className="icon" title="关闭" disabled={saving} onClick={leave}>
          <X size={18} />
        </button>
      </div>
      <div className="db stack">{body}</div>
      {error && (
        <p role="alert" className="error">
          {error}
        </p>
      )}
      {obsolete && (
        <div className="warning">
          日期或内容已变化，旧操作已停用。最新内容为{' '}
          {fresh
            ? habitLabel(fresh) +
              ' · ' +
              frequency(fresh) +
              ' · Lv.' +
              fresh.challenge.level +
              ' · ' +
              fresh.profile.cue +
              ' ' +
              fresh.profile.minimum +
              ' ' +
              fresh.profile.motivation
            : freshChain
              ? freshChain.name +
                ' ' +
                freshChain.anchor +
                ' ' +
                freshChain.reminder +
                ' ' +
                freshChain.steps
                  .map((i) => current.cards.find((v) => v.id === i)?.profile.name)
                  .join(' → ')
              : id
                ? '已删除'
                : current.today}
          {(kind === 'edit' || kind === 'chain') &&
            (!id || fresh || freshChain) &&
            base.instance_id === current.instance_id && (
              <button className="textbtn" onClick={() => setBase(current)}>
                已核对，保留草稿继续编辑
              </button>
            )}
        </div>
      )}
      <div className="df">
        <button className="btn" disabled={saving} onClick={leave}>
          {kind === 'pending' ? '稍后处理' : '关闭'}
        </button>
        {actions}
      </div>
    </dialog>
  );
}
