import { useRef, useEffect, type ReactNode } from 'react';
import { message } from './data';

export function Dialog({
  title,
  action,
  busy,
  error,
  onCancel,
  onConfirm,
  children,
  danger = false,
  disabled = false,
}: {
  title: string;
  action: string;
  busy: boolean;
  error: Error | null;
  onCancel: () => void;
  onConfirm: () => void;
  children: ReactNode;
  danger?: boolean;
  disabled?: boolean;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const dialog = ref.current!;
    dialog.showModal();
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      aria-label={title}
      onCancel={(e) => {
        e.preventDefault();
        if (!busy) onCancel();
      }}
      className="m-auto rounded-2xl bg-white text-slate-800 shadow-xl w-[420px] max-w-[90vw] p-6 backdrop:bg-slate-900/30"
    >
      <h2 className="font-bold text-lg mb-4">{title}</h2>
      <div className="text-sm text-slate-600 space-y-3 break-words">{children}</div>
      {error && (
        <p role="alert" className="text-sm text-red-600 mt-4">
          {message(error)}
        </p>
      )}
      <div className="flex gap-3 justify-end mt-6 text-sm font-semibold">
        <button className="px-4 py-2 rounded-lg bg-gray-100" onClick={onCancel} disabled={busy}>
          取消
        </button>
        <button
          className={
            'px-4 py-2 rounded-lg disabled:opacity-50 text-white ' +
            (danger ? 'bg-red-600 hover:bg-red-700' : 'bg-blue-600 hover:bg-blue-700')
          }
          onClick={onConfirm}
          disabled={busy || disabled}
        >
          {busy ? '处理中…' : action}
        </button>
      </div>
    </dialog>
  );
}
