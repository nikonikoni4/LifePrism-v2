import { useEffect, useRef, useState } from 'react';
import { Check, Copy, Download, FileText, Folder, Image, Monitor, RefreshCw, Send, Smartphone, X } from 'lucide-react';
import './transfer.css';
import { copyTransferImage, createTransferPort } from './transferPort';

export interface TransferItem {
  id: string;
  mine: boolean;
  kind: 'text' | 'image' | 'file';
  name: string;
  text: string;
  size: number;
  status: 'pending' | 'sent' | 'delivered' | 'failed';
  /** Unix seconds. */
  createdAt: number;
  expiresAt: number;
}

export interface TransferPort {
  readonly ready?: boolean;
  readonly notice?: string;
  list(): Promise<TransferItem[]>;
  sync(): Promise<'cloud' | 'lan' | 'waiting'>;
  send(payload: string | File): Promise<void>;
  retry(id: string): Promise<void>;
  read(id: string): Promise<Blob>;
}

const receipts = { pending: '待发送', sent: '已中转，等待接收', delivered: '已送达', failed: '发送失败' };
const maxFile = 8 * 1024 * 1024;
const imageTypes = ['image/png', 'image/jpeg', 'image/gif', 'image/webp'];
const alive = (m: TransferItem) => m.expiresAt * 1000 > Date.now();

function useMounted() {
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);
  return mounted;
}

function useMessages(port: TransferPort, revision: number) {
  const [items, setItems] = useState<TransferItem[]>([]);
  const [unavailable, setUnavailable] = useState('');
  useEffect(() => {
    let active = true;
    let timer: number;
    async function refresh() {
      try {
        const rows = await port.list();
        if (active) {
          setItems(rows.filter(alive).sort((a, b) => a.createdAt - b.createdAt));
          setUnavailable('');
        }
      } catch (error) {
        if (active) {
          const message = error instanceof Error ? error.message : '';
          const paired = message.includes('请先配对');
          const changed = message.includes('设备已切换');
          if (changed || paired) setItems([]);
          setUnavailable(changed ? '设备已切换，请重新打开传输助手。' : paired
            ? '请先配对一台手机，或确认云端只关联一台手机。'
            : '暂时无法更新，正在重试。请确认已开启文件传输。');
        }
      }
      if (active) timer = window.setTimeout(refresh, 3000);
    }
    void refresh();
    return () => { active = false; window.clearTimeout(timer); };
  }, [port, revision]);

  // Expiry is local and independent of network availability.
  useEffect(() => {
    if (!items.length) return;
    const next = items.reduce((min, m) => Math.min(min, m.expiresAt * 1000), Infinity);
    const timer = window.setTimeout(() => setItems(rows => rows.filter(alive)), Math.min(next - Date.now(), 2_147_483_647));
    return () => window.clearTimeout(timer);
  }, [items]);
  return { items, unavailable };
}

function Attachment({ item, port, onError }: {
  item: TransferItem; port: TransferPort; onError: (message: string) => void;
}) {
  const [src, setSrc] = useState('');
  const [saving, setSaving] = useState(false);
  const mounted = useMounted();
  const { id, kind, name, size } = item;
  useEffect(() => {
    setSrc('');
    if (kind !== 'image' || size > maxFile) return;
    let closed = false;
    let url = '';
    void port.read(id).then(blob => {
      if (closed || blob.size > maxFile || !imageTypes.includes(blob.type)) return;
      url = URL.createObjectURL(blob);
      setSrc(url);
    }).catch(() => { /* Leave the file available for manual download. */ });
    return () => { closed = true; if (url) URL.revokeObjectURL(url); };
  }, [port, id, kind, size]);

  async function save() {
    setSaving(true);
    try {
      const blob = await port.read(id);
      if (!mounted.current || !alive(item)) return;
      const a = document.createElement('a');
      a.download = name.replace(/[<>:"/\\|?*]/g, '_') || '附件';
      const url = URL.createObjectURL(blob.slice(0, blob.size, 'application/octet-stream'));
      try { a.href = url; a.click(); }
      finally { window.setTimeout(() => URL.revokeObjectURL(url), 0); }
    } catch {
      onError('暂时无法读取附件，请稍后重试。');
    } finally { setSaving(false); }
  }

  const download = <button type="button" disabled={saving} aria-label={'保存 ' + name} title="保存" onClick={save}>
    <Download size={18} />
  </button>;
  if (!src) return <div className="tp-file">
    <FileText size={30} color="#c35643" />
    <div><strong>{name}</strong><small>{size < 1024 ? size + ' B' : Math.round(size / 1024) + ' KB'}</small></div>
    {download}
  </div>;
  return <Picture src={src} name={name} download={download} onError={() => setSrc('')} />;
}

function Picture({ src, name, download, onError }: {
  src: string; name: string; download: React.ReactNode; onError: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const thumbnail = useRef<HTMLImageElement>(null);
  const original = useRef<HTMLImageElement>(null);
  const [preview, setPreview] = useState(false);
  const [menu, setMenu] = useState<{ left: number; top: number }>();
  const [feedback, setFeedback] = useState('');
  const copying = feedback === '复制中…';
  useEffect(() => {
    if (!feedback || copying) return;
    const timer = window.setTimeout(() => setFeedback(''), 2400);
    return () => window.clearTimeout(timer);
  }, [feedback, copying]);

  async function copy() {
    setMenu(undefined);
    const image = preview ? original.current : thumbnail.current;
    if (!image || copying) return;
    setFeedback('复制中…');
    try {
      await copyTransferImage(image);
      setFeedback('图片已复制');
    } catch { setFeedback('复制失败，请尝试另存图片'); }
  }

  const context = (e: React.MouseEvent) => {
    e.preventDefault();
    e.stopPropagation();
    if (copying) return;
    setMenu({
      left: Math.max(6, Math.min(e.clientX, window.innerWidth - 154)),
      top: Math.max(6, Math.min(e.clientY, window.innerHeight - 62)),
    });
  };
  const controls = <>
    {menu && <div className="tp-context" role="menu" style={menu} onKeyDown={e => {
      if (e.key === 'Escape') { e.preventDefault(); setMenu(undefined); }
    }}>
      <button type="button" role="menuitem" autoFocus onBlur={() => setMenu(undefined)} onClick={copy}>
        <Copy size={16} />复制图片
      </button>
    </div>}
    {feedback && <span className="tp-feedback" role="status">{feedback}</span>}
  </>;
  return <div className="tp-picture">
    <button type="button" aria-label={'预览 ' + name} onContextMenu={context} onClick={() => {
      setMenu(undefined);
      setPreview(true);
      dialog.current?.showModal();
    }}>
      <img ref={thumbnail} src={src} alt={name} onError={onError} />
    </button>
    {download}
    {!preview && controls}
    <dialog ref={dialog} aria-label="图片预览"
      onClose={() => { setPreview(false); setMenu(undefined); }}
      onClick={e => { if (e.target === e.currentTarget) e.currentTarget.close(); }}>
      <div className="tp-tools">
        <button type="button" disabled={copying} aria-label="复制图片" title="复制图片" onClick={copy}>
          <Copy size={18} />复制
        </button>
        {download}
        <button type="button" aria-label="关闭图片预览" title="关闭" onClick={() => dialog.current?.close()}>
          <X size={19} />
        </button>
      </div>
      <img ref={original} src={src} alt="" onContextMenu={context} />
      {preview && controls}
    </dialog>
  </div>;
}

type PanelProps = { port: TransferPort; onClose?: () => void };

export function TransferDialog({ port, onClose }: { port?: TransferPort; onClose: () => void }) {
  const [session] = useState(createTransferPort);
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const node = dialog.current!;
    node.showModal();
    return () => node.close();
  }, []);
  return <dialog
    ref={dialog}
    className="tp-dialog"
    aria-label="文件传输助手"
    onKeyDown={e => e.stopPropagation()}
    onClose={e => { if (!e.currentTarget.open) onClose(); }}
    onClick={e => { if (e.target === e.currentTarget) e.currentTarget.close(); }}
  >
    <TransferPanel port={port ?? session} onClose={() => dialog.current?.close()} />
  </dialog>;
}

export function TransferPanel({ port, onClose }: PanelProps) {
  // A different paired device must never inherit the previous device's rows or drafts.
  const [session, setSession] = useState({ port, key: 0 });
  if (session.port !== port) {
    setSession({ port, key: session.key + 1 });
    return null;
  }
  return <TransferSession key={session.key} port={port} onClose={onClose} />;
}

function TransferSession({ port, onClose }: PanelProps) {
  const mounted = useMounted();
  const [revision, refresh] = useState(0);
  const { items, unavailable } = useMessages(port, revision);
  const [text, setText] = useState('');
  const [files, setFiles] = useState<File[]>([]);
  const [sending, setBusy] = useState(false);
  const [syncing, setSyncing] = useState(false);
  const [result, setResult] = useState('');
  const [syncError, setSyncError] = useState('');
  const subtitle = syncing ? '同步中…' : result && !unavailable && !syncError ? result : '7 天后自动清理';
  useEffect(() => {
    if (!result) return;
    const timer = window.setTimeout(() => setResult(''), 3800);
    return () => window.clearTimeout(timer);
  }, [result]);
  async function syncNow() {
    if (syncing || port.ready === false) return;
    setSyncing(true);
    setSyncError('');
    setResult('');
    try {
      const status = await port.sync();
      setResult(status === 'waiting' ? '等待手机连接，请在手机上打开 LifePrism' :
        status === 'lan' ? '已连接手机' : '已同步');
    } catch (cause) {
      setSyncError(cause instanceof Error && cause.message.includes('仍在同步')
        ? '仍在同步，请稍后查看。' : '同步失败，请检查连接和设备授权后重试。');
    } finally {
      setSyncing(false);
      refresh(n => n + 1);
    }
  }
  const busy = sending || Boolean(unavailable) || port.ready === false;
  const [error, setError] = useState('');
  const stream = useRef<HTMLDivElement>(null);
  const photos = useRef<HTMLInputElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const editor = useRef<HTMLTextAreaElement>(null);
  const latest = items.at(-1);
  const lastSent = items.findLast(m => m.mine)?.id;
  const follow = useRef(true);
  function followBottom() {
    const log = stream.current;
    if (log && follow.current) log.scrollTop = log.scrollHeight;
  }
  useEffect(() => {
    if (!latest?.id || latest.mine) follow.current = true;
    followBottom();
  }, [latest?.id, latest?.mine]);

  const add = (list: FileList) => {
    if (busy) return;
    const added = Array.from(list, file =>
      file.type.startsWith('image/') && !imageTypes.includes(file.type)
        ? new File([file], file.name, { type: 'application/octet-stream', lastModified: file.lastModified })
        : file);
    setFiles(previous => previous.concat(added));
    editor.current?.focus();
  };
  async function submit(retryId?: string) {
    if (busy || (!retryId && !text.trim() && !files.length)) return;
    if (!retryId) {
      if (new TextEncoder().encode(text).length > 65536) {
        setError('文字超过 64 KiB，请分段发送。');
        return;
      }
      const invalid = files.find(f => !f.size || f.size > maxFile);
      if (invalid) {
        setError('「' + invalid.name + '」' + (invalid.size ? '超过 8 MiB，请移除后重试。' : '是空文件，请移除后重试。'));
        return;
      }
    }
    setBusy(true);
    setError('');
    try {
      if (retryId) {
        await port.retry(retryId);
      } else {
        if (text.trim()) { await port.send(text); setText(''); }
        // Remove only accepted payloads. Retrying a partial batch must not resend them.
        for (const file of files) {
          if (!mounted.current) return;
          await port.send(file);
          setFiles(previous => previous.slice(1));
        }
      }
    } catch {
      setError(retryId ? '重试失败，请检查连接。' : '仍有内容未发送，已保留在输入区。');
    } finally {
      setBusy(false);
      refresh(n => n + 1);
    }
  }
  async function copy(value: string) {
    try { await navigator.clipboard.writeText(value); setError(''); setResult('文字已复制'); }
    catch { setError('无法复制，请选中文字后按 Ctrl+C。'); }
  }

  return <section className="tp-panel" aria-label="文件传输助手" data-media-paste-ignore="true"
    onDragOver={e => { if (e.dataTransfer.types.includes('Files')) e.preventDefault(); }}
    onDrop={e => {
      if (e.dataTransfer.files.length) { e.preventDefault(); e.stopPropagation(); add(e.dataTransfer.files); }
    }}
    onPaste={e => {
      if (e.clipboardData.files.length) { e.preventDefault(); e.stopPropagation(); add(e.clipboardData.files); }
    }}>
    <header>
      <span><Send size={20} /></span>
      <div><strong>文件传输助手</strong>
        <small aria-live="polite">{subtitle}</small>
      </div>
      <button type="button" className="tp-sync" onClick={syncNow} disabled={syncing || port.ready === false}
        aria-label="立即同步" title="立即同步传输消息">
        {subtitle === '已同步' ? <Check size={16} /> : <RefreshCw className={syncing ? 'tp-spinning' : ''} size={16} />}
        立即同步
      </button>
      {onClose && <button type="button" aria-label="关闭文件传输助手" title="关闭" onClick={onClose}><X size={20} /></button>}
    </header>
    {(error || unavailable || syncError || port.notice) &&
      <div role="alert">{unavailable || syncError || error || port.notice}</div>}
    <div className="tp-stream" ref={stream} role="log" aria-label="互传消息"
      onScroll={event => {
        const log = event.currentTarget;
        follow.current = log.scrollHeight - log.scrollTop - log.clientHeight < 24;
      }}
      onLoadCapture={followBottom}>
      {!items.length && !unavailable && <p>在这里发送文字、图片或文件</p>}
      {items.map((m, i) => {
        const previous = items[i - 1];
        return <div key={m.id}>
          {(!previous || m.createdAt - previous.createdAt > 300) &&
            <time>{new Date(m.createdAt * 1000).toLocaleString('zh-CN', {
              month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit',
            })}</time>}
          <article className={m.mine ? 'tp-mine' : ''} aria-label={m.mine ? '此电脑' : '我的 iPhone'}>
            <span>{m.mine ? <Monitor size={22} /> : <Smartphone size={22} />}</span>
            <div>
              {m.kind === 'text' ? <div className="tp-text">
                <div>{m.text}</div>
                <button type="button" title="复制文字" aria-label="复制文字" onClick={() => copy(m.text)}>
                  <Copy size={16} />
                </button>
              </div> : <Attachment item={m} port={port} onError={setError} />}
              {m.mine && (m.status !== 'delivered' || m.id === lastSent) && <small>
                {m.status === 'delivered' && <Check size={14} />}{receipts[m.status]}
                {m.status === 'failed' && <button type="button" disabled={busy} onClick={() => submit(m.id)}>重试</button>}
              </small>}
            </div>
          </article>
        </div>;
      })}
    </div>
    <footer>
      {files.length > 0 && <div className="tp-chips lp-scrollbar-x">
        {files.map((file, i) => <button type="button" className="tp-chip" key={i} disabled={busy}
          aria-label={'移除 ' + file.name} onClick={() => setFiles(files.filter((_, n) => n !== i))}>
          <span>{file.name}</span><X size={15}/>
        </button>)}
      </div>}
      <div className="tp-compose">
        <button type="button" disabled={busy} aria-label="添加图片" title="添加图片" onClick={() => photos.current?.click()}><Image size={21}/></button>
        <button type="button" disabled={busy} aria-label="添加文件" title="添加文件" onClick={() => picker.current?.click()}><Folder size={21}/></button>
        {[photos, picker].map((ref, i) => <input key={i} ref={ref} type="file" hidden multiple accept={i ? undefined : 'image/*'}
          onChange={e => { if (e.target.files) add(e.target.files); e.target.value = ''; }} />)}
        <textarea ref={editor} rows={1} title="Enter 发送 · Shift + Enter 换行" readOnly={busy} value={text} aria-label="消息" placeholder="输入消息，或将文件拖到这里"
          onChange={e => setText(e.target.value)} onKeyDown={e => {
            if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing && e.keyCode !== 229) {
              e.preventDefault(); void submit();
            }
          }} />
        <button type="button" className="tp-send" disabled={busy || (!files.length && !text.trim())} onClick={() => submit()}>发送 <Send size={16}/></button>
      </div>
    </footer>
  </section>;
}
