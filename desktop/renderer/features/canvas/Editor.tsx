import { ArrowLeft, ArrowRight, Trash2, LayoutGrid, Plus, X } from 'lucide-react';
import type { ReactNode } from 'react';
import type { Widget, WidgetDefinition, Size, CanvasView } from '@renderer/shared/widgets';

export function Library({
  definitions,
  view,
  items,
  add,
  close,
}: {
  definitions: readonly WidgetDefinition[];
  view: CanvasView;
  items: Widget[];
  add: (widget: Widget, def: WidgetDefinition) => void;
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
        {definitions.map((def) => {
          const { icon: Icon, title, detail, kind } = def;
          const present = !def.repeatable && items.some((w) => w.kind === kind);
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
                    onClick={() => add(def.create(crypto.randomUUID(), def.views[view]!.size), def)}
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
const names = { l: '大卡', s: '小卡', m: '宽卡' };
export function Toolbar({
  widget,
  name,
  sizes,
  index,
  count,
  resize,
  move,
  remove,
  children,
}: {
  widget: Widget;
  name: string;
  sizes: readonly Size[];
  index: number;
  count: number;
  resize: (size: Size) => void;
  move: (to: number) => void;
  remove: () => void;
  children?: ReactNode;
}) {
  return (
    <div className="lp-editbar">
      {sizes.length > 1 && (
        <div role="group" aria-label={name + '尺寸'} className="size-pick">
          {sizes.map((size) => (
            <button
              key={size}
              className="size"
              aria-pressed={widget.size === size}
              aria-label={name + '切换至' + names[size]}
              onClick={() => resize(size)}
            >
              <span aria-hidden="true" className={'swatch ' + size} />
              {names[size]}
            </button>
          ))}
        </div>
      )}
      {children}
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
        <button className="lp-ghost" aria-label={'移除' + name} data-cmd="remove" onClick={remove}>
          <Trash2 className="lp-i" />
        </button>
      </div>
    </div>
  );
}
