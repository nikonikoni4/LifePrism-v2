import { useState } from 'react';
import { createVisitState } from '@renderer/shared/navigation';
import { Monitor } from 'lucide-react';
import type { CardProps } from '@renderer/shared/widgets';
import { Loading } from '@renderer/shared/ui/Summary';
import type { useReportActivity } from './data';

const selections = createVisitState<string[]>();
export function useChartState({ nav, instance, widget, date }: CardProps) {
  const key = JSON.stringify([instance, widget.id, date]);
  const [value, setValue] = useState<string[]>(() => selections.get(nav, key) ?? []);
  function update(next: string[]) {
    setValue(next);
    selections.set(nav, key, next);
  }
  return [value, update] as const;
}

export function Empty({ result, label }: { result: ReturnType<typeof useReportActivity>; label: string }) {
  if (result.pending || result.error) return <Loading failed={result.error} retry={result.retry} />;
  return (
    <div className="rp-no-data">
      <Monitor size={26} />
      {label}
    </div>
  );
}
export function Dot({ color }: { color: string }) {
  return <i className="rp-dot" style={{ backgroundColor: color }} />;
}
