import { useMemo } from 'react';
import { Clock3, Image as ImageIcon } from 'lucide-react';
import type { RecordConfig } from '@bridge/home';
import type { MediaAttachmentDto, RecordTypeDto, RecordEntryDto } from '@bridge/types';
import { buildMediaContentUrl } from '@renderer/features/media';
import { Sparkline } from '../Sparkline';
import { getTodayLocalDateKey } from '@renderer/shared/navigation';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import {
  entryPhotos,
  isPurePhotoRecord,
  modeNames,
  recentPhotos,
  recordsInRange,
  selectedFields,
} from './records';
import { Books } from '@renderer/shared/ui/Illustrations';
import { Summary, Loading, preview, clock } from '@renderer/shared/ui/Summary';

function Photos({
  items,
  media,
  failed,
  retry,
}: {
  items: RecordEntryDto[];
  media?: readonly MediaAttachmentDto[];
  failed?: boolean;
  retry?: () => void;
}) {
  const generation = useBackendStatusStore((s) => s.status.connectionGen);
  const mediaRevision = useBackendStatusStore((s) => s.revisions.media ?? 0);
  if (!media) return <Loading failed={Boolean(failed)} retry={retry ?? (() => {})} />;
  const photos = recentPhotos(items, media);
  if (!photos.length) return <p className="lp-sub">这段时间没有照片</p>;
  return (
    <div className="photo-grid">
      {photos.map((photo, i) => (
        <img
          key={photo.id + ':' + mediaRevision}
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
  media,
  mediaError,
  retryMedia,
  wide,
  today,
  configure,
}: {
  config: RecordConfig | null;
  type?: RecordTypeDto;
  entries: RecordEntryDto[];
  media?: readonly MediaAttachmentDto[];
  mediaError?: boolean;
  retryMedia?: () => void;
  wide: boolean;
  today: string;
  configure: () => void;
}) {
  const generation = useBackendStatusStore((s) => s.status.connectionGen);
  const mediaRevision = useBackendStatusStore((s) => s.revisions.media ?? 0);
  const items = useMemo(
    () => (type && config ? recordsInRange(entries, type, config, today) : []),
    [type, config, entries, today],
  );
  const fields = type && config ? selectedFields(type, config.highlights) : [];
  const trend =
    config?.mode === 'trend'
      ? type?.fields.find((f) => f.active && f.kind !== 'text' && f.field_key === config.field)
      : undefined;

  if (!config || !type) {
    return (
      <Summary
        title={config ? '记录类型已不可用' : '选择你想看的记录'}
        art={!wide ? <Books /> : null}
        meta={
          <button className="configure" onClick={configure}>
            {config ? '重新配置' : '选择记录类型'}
          </button>
        }
      />
    );
  }

  if (config.mode === 'trend' && !trend) {
    return (
      <Summary
        title="趋势字段已停用"
        art={!wide ? <Books /> : null}
        meta={
          <button className="configure" onClick={configure}>
            重新配置
          </button>
        }
      />
    );
  }

  const latest = items[0];
  const latestPhotos = latest && media ? entryPhotos(latest.id, media) : [];
  const purePhoto = isPurePhotoRecord(latest, latestPhotos, config.mode);
  const hasMixedPhoto = Boolean(
    latest && latestPhotos.length > 0 && !purePhoto && config.mode !== 'trend',
  );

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
    const photos = media ? entryPhotos(e.id, media) : [];
    const fallbackTitle = photos.length ? photos.length + ' 张照片' : '无正文记录';
    const title = text.title || parts[0] || fallbackTitle;
    return {
      title,
      excerpt: text.excerpt,
      fields: parts.filter((s) => s !== title).join(' · '),
      firstPhoto: photos[0],
    };
  };

  const summary = latest && describe(latest);
  const title =
    trend && latest
      ? String(latest.fields[trend.field_key]) + (trend.unit ? ' ' + trend.unit : '')
      : summary?.title;
  const highlights =
    trend && latest
      ? fields
          .filter((f) => f.field_key !== trend.field_key && latest.fields[f.field_key] !== undefined)
          .map((f) => f.display_name + ' ' + String(latest.fields[f.field_key]).slice(0, 80) + f.unit)
          .join(' · ')
      : summary?.fields;
  const extra = trend ? trend.display_name : summary?.excerpt;

  const extensionBlock = wide ? (
    <>
      <div className="extra-label">
        {modeNames[config.mode]}
        <span>近 {config.days} 天</span>
      </div>
      {config.mode === 'recent' ? (
        items.length ? (
          <div className="recents">
            {items.slice(0, 3).map((item) => {
              const info = describe(item);
              return (
                <div key={item.id} className={info.firstPhoto ? 'with-thumb' : undefined}>
                  <time>{stamp(item)}</time>
                  <span>{info.title}</span>
                  {info.firstPhoto && (
                    <img
                      className="recents-thumb"
                      src={buildMediaContentUrl(generation, info.firstPhoto.id)}
                      alt=""
                      loading="lazy"
                    />
                  )}
                </div>
              );
            })}
          </div>
        ) : (
          <p className="lp-sub">近 {config.days} 天暂无记录</p>
        )
      ) : config.mode === 'photos' ? (
        <Photos items={items} media={media} failed={mediaError} retry={retryMedia} />
      ) : items.length > 1 ? (
        <Sparkline
          color="var(--lp-mark)"
          values={items.map((e) => Number(e.fields[config.field])).reverse()}
        />
      ) : (
        <p className="lp-sub">至少两次有数值的记录才能显示趋势</p>
      )}
    </>
  ) : null;

  // Scheme A — Pure photo on Small card: full-bleed cover background with bottom scrim metadata.
  if (purePhoto && latest && !wide) {
    const coverPhoto = latestPhotos[0]!;
    return (
      <div className="record-cover-body">
        <img
          className="record-cover-bg"
          key={coverPhoto.id + ':' + mediaRevision}
          src={buildMediaContentUrl(generation, coverPhoto.id)}
          alt={type.name + '最新照片'}
          loading="lazy"
        />
        <div className="record-cover-scrim" aria-hidden="true" />
        <div className="record-cover-meta">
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
        </div>
      </div>
    );
  }

  // Scheme A — Pure photo on Wide card: rounded cover in left column + extension on right.
  if (purePhoto && latest && wide) {
    const coverPhoto = latestPhotos[0]!;
    return (
      <div className="note-layout">
        <div className="record-left-cover">
          <img
            key={coverPhoto.id + ':' + mediaRevision}
            src={buildMediaContentUrl(generation, coverPhoto.id)}
            alt={type.name + '最新照片'}
            loading="lazy"
          />
          <div className="record-cover-scrim" aria-hidden="true" />
          <div className="record-left-cover-top">
            {latestPhotos.length > 1 && (
              <span className="record-photo-pill">
                <ImageIcon className="lp-i" />
                {latestPhotos.length} 张
              </span>
            )}
          </div>
          <div className="record-cover-meta">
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
          </div>
        </div>
        <div className="lp-extra">{extensionBlock}</div>
      </div>
    );
  }

  // Scheme A — Photo + text mixed: left text + right square thumbnail (no <Books /> overlap).
  if (hasMixedPhoto && latest) {
    const coverPhoto = latestPhotos[0]!;
    return (
      <div className="note-layout">
        <div className="record-body-row">
          <div className="snippet">
            <div className="lp-journal">
              <strong title={title}>{title}</strong>
              {extra && <span>{extra}</span>}
            </div>
            <div className="lp-meta">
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
            </div>
          </div>
          <div className="record-body-thumb">
            <img
              key={coverPhoto.id + ':' + mediaRevision}
              src={buildMediaContentUrl(generation, coverPhoto.id)}
              alt={type.name + '配图'}
              loading="lazy"
            />
            {latestPhotos.length > 1 && (
              <span className="record-thumb-more">+{latestPhotos.length - 1}</span>
            )}
          </div>
        </div>
        {wide && <div className="lp-extra">{extensionBlock}</div>}
      </div>
    );
  }

  // Text-only / numeric / empty state: zero photo placeholder; <Books /> only on small card.
  return (
    <Summary
      title={title || '近 ' + config.days + ' 天暂无' + (trend ? '数值' : '记录')}
      excerpt={extra}
      art={!wide ? <Books /> : null}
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
      {extensionBlock}
    </Summary>
  );
}
