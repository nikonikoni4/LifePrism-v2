import { createContext, type ComponentType, type ReactNode } from 'react';
import type { LucideIcon } from 'lucide-react';
import { widgetSchema, type CanvasView, type Widget } from '@bridge/home';
import type { NavTarget, PageNavContext } from './navigation';

export type { CanvasView, Widget };
export type Period = Exclude<CanvasView, 'home'>;
export type Size = Widget['size'];
export interface CanvasTime {
  view: CanvasView;
  today: string;
  date: string;
  days: readonly string[];
  openDay: (date: string) => void;
}
export interface CardContent {
  name?: string;
  icon?: LucideIcon;
  badge?: ReactNode;
  accentColor?: string;
  cover?: boolean;
  target?: NavTarget;
  extra?: ReactNode;
  tools?: ReactNode;
  children: ReactNode;
  // Some charts render their own heading and must put the frame action in it.
  header?: (action: ReactNode) => ReactNode;
}
export interface CardProps extends CanvasTime {
  instance: string;
  nav: PageNavContext;
  widget: Widget;
  frame: (content: CardContent) => ReactNode;
  update: (next: Widget) => void;
  prune: () => void;
  configure: () => void;
  editing: boolean;
}
export interface SettingsProps {
  widget: Widget;
  instance: string;
  apply: (next: Widget) => void;
  close: () => void;
}
/**
 * Contribute cards in the owning module's widgets collection. Only views with
 * an order participate in fresh layouts. Never merge defaults into a saved
 * layout: an omitted widget may have been intentionally removed by the user.
 * See the habits.checkin example in tests/components/Canvas.test.tsx.
 */
export interface WidgetDefinition {
  kind: Widget['kind'];
  title: string;
  detail: string;
  icon: LucideIcon;
  sizes: readonly Size[];
  // Absent view = unavailable. No order = library only.
  views: Partial<Record<CanvasView, { size: Size; order?: number }>>;
  create: (id: string, size: Size) => Widget;
  component: ComponentType<CardProps>;
  repeatable?: boolean;
  settings?: ComponentType<SettingsProps>;
  configureOnAdd?: boolean;
}
export function buildWidgetRegistry(
  definitions: readonly WidgetDefinition[],
): ReadonlyMap<string, WidgetDefinition> {
  const registry = new Map<string, WidgetDefinition>();
  for (const def of definitions) {
    if (registry.has(def.kind)) throw new Error('Duplicate widget: ' + def.kind);
    if (!def.sizes.length || !Object.keys(def.views).length || (def.configureOnAdd && !def.settings))
      throw new Error('Invalid widget: ' + def.kind);
    for (const view of Object.values(def.views)) {
      if (!def.sizes.includes(view.size)) throw new Error('Invalid default size: ' + def.kind);
    }
    for (const size of def.sizes) {
      const item = widgetSchema.parse(def.create('sample', size));
      if (item.id !== 'sample' || item.kind !== def.kind || item.size !== size)
        throw new Error('Invalid widget factory: ' + def.kind);
    }
    registry.set(def.kind, def);
  }
  return registry;
}
export const WidgetRegistry = createContext<ReturnType<typeof buildWidgetRegistry>>(new Map());
export function defaultWidgets(definitions: readonly WidgetDefinition[], view: CanvasView): Widget[] {
  return definitions
    .flatMap((def) => {
      const placement = def.views[view];
      return placement?.order === undefined ? [] : [{ def, placement, order: placement.order }];
    })
    .sort((a, b) => a.order - b.order)
    .map(({ def, placement }) => def.create(def.kind, placement.size));
}
export function reportViews(size: Size, order?: number, monthly: Size = size) {
  return { daily: { size, order }, weekly: { size, order }, monthly: { size: monthly, order } };
}
export function extension(kind: `${string}.${string}`) {
  return { kind, create: (id: string, size: Size) => ({ id, kind, size }) };
}
