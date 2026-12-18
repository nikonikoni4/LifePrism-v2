import {
  ArrowLeft,
  ArrowRight,
  BookOpen,
  Bookmark,
  Compass,
  Monitor,
  Plus,
  Settings2,
  Smile,
  Trash2,
  X,
  LayoutGrid,
} from 'lucide-react';
import type { Widget } from '@bridge/home';

export const definitions = {
  diary: { title: '今日日记', icon: BookOpen, detail: '日记摘要或近七天写作情况' },
  activity: { title: '电脑活动', icon: Monitor, detail: '主分类、子分类和应用的活跃时长' },
  mood: { title: '今日心情', icon: Smile, detail: '最近心情或一天的变化' },
  record: { title: '自定义记录', icon: Bookmark, detail: '最近记录、数值趋势或照片回顾，可重复添加' },
  principle: { title: '价值与承诺', icon: Compass, detail: '个人价值、行动或生效承诺' },
};

function newWidget(kind: Widget['kind']): Widget {
  const id = crypto.randomUUID();
  switch (kind) {
    case 'principle':
      return { id, kind, size: 's', source: 'values' };
    case 'record':
      return { id, kind, size: 's', config: null };
    case 'activity':
      return { id, kind, size: 'l' };
    default:
      return { id, kind, size: 's' };
  }
}
export function Library({
  items,
  add,
  close,
}: {
  items: Widget[];
  add: (w: Widget) => void;
  close: () => void;
}) {
  return (
    <section className="lp-panel">
      <header>
        <h2>
          <LayoutGrid className="lp-i" />
          添加组件
        </h2>
        <button className="lp-ghost" aria-label="关闭组件库" onClick={close}>
          <X className="lp-i" />
        </button>
      </header>
      <div className="lp-list">
        {(Object.keys(definitions) as Widget['kind'][]).map((kind) => {
          const { title, detail, icon: Icon } = definitions[kind];
          const present = kind !== 'record' && items.some((w) => w.kind === kind);
          return (
            <div className="lp-option" key={kind}>
              <div>
                <span className="lp-line">
                  <Icon className="lp-i" />
                  {title}
                </span>
                {present ? (
                  <span className="lp-sub">已添加</span>
                ) : (
                  <button
                    className="lp-pill"
                    aria-label={'添加' + title}
                    onClick={() => add(newWidget(kind))}
                  >
                    <Plus className="lp-i" />
                    添加
                  </button>
                )}
              </div>
              <p>{detail}</p>
            </div>
          );
        })}
      </div>
    </section>
  );
}

export function Toolbar({
  widget,
  name,
  index,
  count,
  update,
  move,
  remove,
  configure,
}: {
  widget: Widget;
  name: string;
  index: number;
  count: number;
  update: (widget: Widget) => void;
  move: (to: number) => void;
  remove: () => void;
  configure: () => void;
}) {
  const activity = widget.kind === 'activity';
  const sizes = activity ? ['大卡', '宽卡'] : ['小卡', '宽卡'];
  return (
    <div className="lp-editbar">
      <div role="group" aria-label={name + '尺寸'} className="size-pick">
        {sizes.map((label, i) => {
          const size = i ? 'm' : activity ? 'l' : 's';
          return (
            <button
              key={label}
              className="size"
              aria-pressed={widget.size === size}
              aria-label={name + '切换至' + label}
              onClick={() =>
                update(activity ? { ...widget, size: i ? 'm' : 'l' } : { ...widget, size: i ? 'm' : 's' })
              }
            >
              <span aria-hidden="true" className={'swatch ' + size} />
              {label}
            </button>
          );
        })}
      </div>
      {widget.kind === 'principle' && (
        <select
          aria-label="切换展示内容"
          data-choose=""
          value={widget.source}
          onChange={(e) =>
            update({ ...widget, source: e.target.value === 'values' ? 'values' : 'commitments' })
          }
        >
          <option value="values">个人价值</option>
          <option value="commitments">生效承诺</option>
        </select>
      )}
      {widget.kind === 'record' && (
        <button className="lp-ghost" aria-label={'配置' + name} onClick={configure}>
          <Settings2 className="lp-i" />
          配置
        </button>
      )}
      <div className="move-set">
        <button
          className="lp-ghost"
          aria-label={'前移' + name}
          disabled={!index}
          onClick={() => move(index - 1)}
        >
          <ArrowLeft className="lp-i" />
        </button>
        <button
          className="lp-ghost"
          aria-label={'后移' + name}
          disabled={index === count - 1}
          onClick={() => move(index + 1)}
        >
          <ArrowRight className="lp-i" />
        </button>
        <button className="lp-ghost" data-cmd="remove" aria-label={'移除' + name} onClick={remove}>
          <Trash2 className="lp-i" />
        </button>
      </div>
    </div>
  );
}
