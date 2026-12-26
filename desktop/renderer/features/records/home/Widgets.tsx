import { useEffect, useMemo } from 'react';
import { Image as ImageIcon, NotebookPen, Settings2 } from 'lucide-react';
import type { CardProps, SettingsProps } from '@renderer/shared/widgets';
import { Loading } from '@renderer/shared/ui/Summary';
import { useOwnerTypeMedia } from '@renderer/features/media';
import { getTodayLocalDateKey } from '@renderer/shared/time';
import { icons } from '../Views';
import { useRecords } from '../api';
import { recordWindowOptions } from '../range';
import {
  entryPhotos,
  isPurePhotoRecord,
  recordsInRange,
} from './records';
import { RecordCard } from './RecordCard';
import { RecordSettings } from './RecordSettings';

export function RecordHome({ widget, frame, configure, prune, today, instance }: CardProps) {
  const cfg = widget.kind === 'record' ? widget.config : null;
  const records = useRecords(instance, recordWindowOptions(today, cfg?.days ?? 7));
  const type = records.data?.types.find(
    (t) => t.source_kind === 'manual' && t.id === cfg?.typeId,
  );
  const missingDeletedType = Boolean(records.isSuccess && cfg && !type);
  const ownerIds = useMemo(() => {
    if (!type || !cfg || cfg.mode === 'trend' || !records.data) return [];
    return [...new Set(recordsInRange(records.data.entries, type, cfg, today).map((entry) => entry.id))];
  }, [type, cfg, records.data, today]);
  const media = useOwnerTypeMedia('custom_record', {
    ownerIds,
    enabled: Boolean(type && cfg && cfg.mode !== 'trend' && records.data),
  });

  useEffect(() => {
    if (missingDeletedType) {
      prune();
    }
  }, [missingDeletedType, prune]);

  const latestPhotoCount = useMemo(() => {
    if (!type || !cfg || !records.data || !media.data) return 0;
    const items = recordsInRange(records.data.entries, type, cfg, today);
    const latest = items[0];
    if (!latest) return 0;
    const photos = entryPhotos(latest.id, media.data);
    return isPurePhotoRecord(latest, photos, cfg.mode) ? photos.length : 0;
  }, [type, cfg, records.data, media.data, today]);

  if (widget.kind !== 'record' || missingDeletedType) return null;

  const isWide = widget.size === 'm';
  const cover = !isWide && latestPhotoCount > 0;
  const TypeIcon =
    type && Object.hasOwn(icons, type.icon) ? (icons[type.icon] ?? NotebookPen) : undefined;

  return frame({
    name: type?.name,
    icon: TypeIcon,
    accentColor: type?.color,
    cover,
    badge: type?.archived ? <span className="cr-archived-badge">已归档</span> : undefined,
    extra:
      cover && latestPhotoCount > 1 ? (
        <span className="record-photo-pill" aria-label={latestPhotoCount + ' 张照片'}>
          <ImageIcon className="lp-i" />
          {latestPhotoCount} 张
        </span>
      ) : undefined,
    target: { targetId: 'records.home', params: { typeId: cfg?.typeId } },
    tools: (
      <button className="lp-ghost" aria-label={'配置' + (type?.name ?? '自定义记录')} onClick={configure}>
        <Settings2 className="lp-i" />
        配置
      </button>
    ),
    children: records.data ? (
      <RecordCard
        config={cfg}
        type={type}
        entries={records.data.entries}
        media={media.data}
        mediaError={media.isError}
        retryMedia={() => void media.refetch()}
        wide={isWide}
        today={today}
        configure={configure}
      />
    ) : (
      <Loading failed={records.isError} retry={records.refetch} />
    ),
  });
}

export function HomeSettings({ widget, instance, apply, close }: SettingsProps) {
  const records = useRecords(instance, recordWindowOptions(getTodayLocalDateKey(), 7));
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
