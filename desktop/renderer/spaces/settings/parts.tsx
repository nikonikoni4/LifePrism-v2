import { useEffect, useRef, type ReactNode } from 'react';
import { X } from 'lucide-react';
import { useQuery } from '@tanstack/react-query';
import { useBackendStatusStore } from '@renderer/platform/backendStore';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import type { Results } from '@bridge/settings';

export function useSettings<
  K extends
    | 'shell'
    | 'storage'
    | 'capture'
    | 'device'
    | 'host'
    | 'peers'
    | 'history'
    | 'models'
    | 'classification',
>(kind: K, interval?: number) {
  const status = useBackendStatusStore((s) => s.status);
  return useQuery<Results[K]>({
    queryKey: ['settings', kind, status.connectionGen],
    queryFn: () => requestSettings({ kind }) as Promise<Results[K]>,
    enabled: kind === 'shell' || status.state === 'ready',
    retry: false,
    gcTime: kind === 'models' ? 0 : undefined,
    refetchInterval: interval,
    refetchOnWindowFocus: kind !== 'models',
  });
}

export function message(err: unknown) {
  return (err instanceof Error ? err.message : '操作未完成，请重试').replace(
    /^Error invoking remote method '[^']+': (Error: )?/,
    '',
  );
}
export function Load({ error }: { error: unknown }) {
  return (
    <p role="status" className={error ? 'danger' : 'small'}>
      {error ? message(error) : '正在读取本机设置…'}
    </p>
  );
}

export function Panel({
  title,
  action,
  children,
  footer,
}: {
  title: ReactNode;
  action?: ReactNode;
  children: ReactNode;
  footer?: ReactNode;
}) {
  return (
    <section className="panel">
      <div className="inset">
        <div className="paneltitle">
          <h2>{title}</h2>
          {action}
        </div>
        {children}
      </div>
      {footer}
    </section>
  );
}
export function Row({
  label,
  description,
  children,
  icon,
}: {
  label: ReactNode;
  description?: ReactNode;
  children?: ReactNode;
  icon?: ReactNode;
}) {
  return (
    <div className="row">
      <div className="flex">
        {icon && <div className="titleIcon">{icon}</div>}
        <div>
          <h3>{label}</h3>
          {description && <p>{description}</p>}
        </div>
      </div>
      {children}
    </div>
  );
}
export function Switch({
  label,
  value,
  onChange,
  disabled,
}: {
  label: string;
  value: boolean;
  onChange: (v: boolean) => void;
  disabled?: boolean;
}) {
  return (
    <button
      role="switch"
      aria-label={label}
      className={'switch ' + (value ? 'on' : '')}
      aria-checked={value}
      disabled={disabled}
      onClick={() => onChange(!value)}
    />
  );
}
export function Modal({
  title,
  onClose,
  children,
}: {
  title: string;
  onClose: () => void;
  children: ReactNode;
}) {
  const el = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const d = el.current;
    d?.showModal();
    return () => d?.close();
  }, []);
  return (
    <dialog
      ref={el}
      aria-label={title}
      onCancel={(e) => {
        e.preventDefault();
        onClose();
      }}
    >
      <div className="paneltitle">
        <h2>{title}</h2>
        <button className="icon" onClick={onClose} aria-label="关闭">
          <X />
        </button>
      </div>
      {children}
    </dialog>
  );
}
