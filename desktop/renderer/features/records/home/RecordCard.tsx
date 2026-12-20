import { useMemo } from 'react';
import { Clock3 } from 'lucide-react';
import type { RecordConfig } from '@bridge/home';
import type { RecordTypeDto, RecordEntryDto } from '@bridge/types';
import { buildMediaContentUrl, useOwnerTypeMedia } from '@renderer/features/media';
import { Sparkline } from '../Sparkline';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { modeNames, recentPhotos, recordsInRange, selectedFields } from './records';
import { Books } from '@renderer/shared/ui/Illustrations';
import { Summary, Loading, preview, clock } from '@renderer/shared/ui/Summary';

function Photos({ items }: { items: RecordEntryDto[] }) {
  const { data, isError, refetch } = useOwnerTypeMedia('custom_record');
  const generation = useBackendStatusStore((s) => s.status.connectionGen);
  if (!data) return <Loading failed={isError} retry={refetch} />;
  const photos = recentPhotos(items, data);
  if (!photos.length) return <p className="lp-sub">这段时间没有照片</p>;
  return (
    <div className="photo-grid">
      {photos.map((photo, i) => (
        <img
          key={photo.id}
          src={buildMediaContentUrl(generation, photo.id)}
          alt={'记录照片 ' + (i + 1)}
          loading="lazy"
        />
      ))}
    </div>
  );
}

export function RecordCard({
  config,
  type,
  entries,
  wide,
  today,
  configure,
}: {
  config: RecordConfig | null;
  type?: RecordTypeDto;
  entries: RecordEntryDto[];
  wide: boolean;
  today: string;
  configure: () => void;
}) {
  const items = useMemo(
    () => (type && config && !type.archived ? recordsInRange(entries, type, config, today) : []),
    [type, config, entries, today],
  );
  const fields = type && config ? selectedFields(type, config.highlights) : [];
  const trend =
    config?.mode === 'trend'
      ? type?.fields.find((f) => f.active && f.kind !== 'text' && f.field_key === config.field)
      : undefined;
  const problem = !config
    ? '选择记录类型'
    : !type || type.archived
      ? '记录类型已不可用'
      : (config.mode === 'trend' && !trend) || fields.length !== config.highlights.length
        ? '记录字段已停用'
        : '';
  if (!config || !type || problem)
    return (
      <Summary
        title={config ? problem : '选择你想看的记录'}
        art={<Books />}
        meta={
          <button className="configure" onClick={configure}>
            {config ? '重新配置' : '选择记录类型'}
          </button>
        }
      />
    );
  const latest = items[0];
  const stamp = (entry: RecordEntryDto) => {
    const date = getTodayLocalDateKey(new Date(entry.occurred_at));
    return (date === today ? '' : date.slice(5).replace('-', '/') + ' ') + clock(entry.occurred_at);
  };
  const describe = (e: RecordEntryDto) => {
    const parts = fields.flatMap((f) => {
      const v = e.fields[f.field_key];
      return v === undefined || v === ''
        ? []
        : [f.display_name + ' ' + String(v).slice(0, 80) + (f.unit ? ' ' + f.unit : '')];
    });
    const text = preview(e.content_md);
    const title = text.title || parts[0] || '无正文记录';
    return { title, excerpt: text.excerpt, fields: parts.filter((s) => s !== title).join(' · ') };
  };
  const summary = latest && describe(latest);
  const title = trend && latest ? String(latest.fields[trend.field_key]) + ' ' + trend.unit : summary?.title;
  const highlights =
    trend && latest
      ? fields
          .filter((f) => f.field_key !== trend.field_key && latest.fields[f.field_key] !== undefined)
          .map((f) => f.display_name + ' ' + String(latest.fields[f.field_key]).slice(0, 80) + f.unit)
          .join(' · ')
      : summary?.fields;
  const extra = trend ? trend.display_name : summary?.excerpt;
  return (
    <Summary
      title={title || '近 ' + config.days + ' 天暂无' + (trend ? '数值' : '记录')}
      excerpt={extra}
      art={<Books />}
      meta={
        latest && (
          <>
            {highlights && (
              <>
                <span className="highlight" title={highlights}>
                  {highlights}
                </span>
                <i />
              </>
            )}
            <span>
              <Clock3 className="lp-i" />
              {stamp(latest)}
            </span>
          </>
        )
      }
    >
      {wide && (
        <>
          <div className="extra-label">
            {modeNames[config.mode]}
            <span>近 {config.days} 天</span>
          </div>
          {config.mode === 'recent' ? (
            <div className="recents">
              {items.slice(0, 3).map((item) => (
                <div key={item.id}>
                  <time>{stamp(item)}</time>
                  <span>{describe(item).title}</span>
                </div>
              ))}
            </div>
          ) : config.mode === 'photos' ? (
            <Photos items={items} />
          ) : items.length > 1 ? (
            <Sparkline
              color="var(--lp-mark)"
              values={items.map((e) => Number(e.fields[config.field])).reverse()}
            />
          ) : (
            <p className="lp-sub">至少两次有数值的记录才能显示趋势</p>
          )}
        </>
      )}
    </Summary>
  );
}
