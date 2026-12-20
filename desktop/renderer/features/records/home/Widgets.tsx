import { Settings2 } from 'lucide-react';
import type { CardProps, SettingsProps } from '@renderer/shared/widgets';
import { Loading } from '@renderer/shared/ui/Summary';
import { useRecords } from '../api';
import { RecordCard } from './RecordCard';
import { RecordSettings } from './RecordSettings';

export function RecordHome({ widget, frame, configure, today, instance }: CardProps) {
  const records = useRecords(instance);
  if (widget.kind !== 'record') return null;
  const type = records.data?.types.find((t) => t.source_kind === 'manual' && t.id === widget.config?.typeId);
  return frame({
    name: type?.name,
    target: { targetId: 'records.home', params: { typeId: widget.config?.typeId } },
    tools: (
      <button className="lp-ghost" aria-label={'配置' + (type?.name ?? '自定义记录')} onClick={configure}>
        <Settings2 className="lp-i" />
        配置
      </button>
    ),
    children: records.data ? (
      <RecordCard
        config={widget.config}
        type={type}
        entries={records.data.entries}
        wide={widget.size === 'm'}
        today={today}
        configure={configure}
      />
    ) : (
      <Loading failed={records.isError} retry={records.refetch} />
    ),
  });
}
export function HomeSettings({ widget, instance, apply, close }: SettingsProps) {
  const records = useRecords(instance);
  if (widget.kind !== 'record') return null;
  return (
    <RecordSettings
      types={records.data?.types.filter((t) => t.source_kind === 'manual') ?? []}
      initial={widget.config}
      loading={records.isPending}
      failed={records.isError}
      retry={records.refetch}
      close={close}
      apply={(config) => apply({ ...widget, config })}
    />
  );
}
