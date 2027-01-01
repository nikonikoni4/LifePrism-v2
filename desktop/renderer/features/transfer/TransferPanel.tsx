import { useEffect, useRef, useState } from 'react';
import { Clock, Copy, Download, FileText, Folder, Image, Monitor, Send, Smartphone, X } from 'lucide-react';
import './transfer.css';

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
  list(): Promise<TransferItem[]>;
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
  const [unavailable, setUnavailable] = useState(false);
  useEffect(() => {
    let active = true;
    let timer: number;
    async function refresh() {
      try {
        const rows = await port.list();
        if (active) {
          setItems(rows.filter(alive).sort((a, b) => a.createdAt - b.createdAt));
          setUnavailable(false);
        }
      } catch {
        if (active) setUnavailable(true);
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
  const dialog = useRef<HTMLDialogElement>(null);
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
  }, [port, id, kind, size, item.status]);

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
  return <div className="tp-picture">
    <button type="button" aria-label={'预览 ' + name} onClick={() => dialog.current?.showModal()}>
      <img src={src} alt={name} onError={() => setSrc('')} />
    </button>
    {download}
    <dialog ref={dialog} aria-label="图片预览">
      <div>{download}<button type="button" aria-label="关闭" onClick={() => dialog.current?.close()}><X size={18}/></button></div>
      <img src={src} alt="" />
    </dialog>
  </div>;
}

type PanelProps = { port?: TransferPort; onClose?: () => void };

export function TransferDialog({ port, onClose }: { port?: TransferPort; onClose: () => void }) {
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
    <TransferPanel port={port} onClose={() => dialog.current?.close()} />
  </dialog>;
}

export function TransferPanel({ port, onClose }: PanelProps) {
  // A different paired device must never inherit the previous device's rows or drafts.
  const [session, setSession] = useState({ port, key: 0 });
  if (session.port !== port) {
    setSession({ port, key: session.key + 1 });
    return null;
  }
  const header = <header>
    <span><Send size={22} /></span>
    <div><strong>文件传输助手</strong><small>{port ? '此电脑 · 我的 iPhone' : '本机预览'}</small></div>
    {port && <small><Clock size={15} />7 天后自动清理</small>}
    {onClose && <button type="button" aria-label="关闭文件传输助手" title="关闭" onClick={onClose}><X size={20} /></button>}
  </header>;

  // No port means no file pickers, reads, background polling or simulated receipts.
  if (!port) return <section className="tp-panel" aria-label="文件传输助手" data-media-paste-ignore="true">
    {header}
    <div className="tp-empty">
      <Send size={40} strokeWidth={1.5} />
      <strong>传输通道尚未接入</strong>
      <p>当前版本暂不能收发文字、图片或文件。</p>
    </div>
    <footer>
      <div>
        <button type="button" disabled aria-label="添加图片"><Image size={21}/></button>
        <button type="button" disabled aria-label="添加文件"><Folder size={21}/></button>
        <button type="button" className="tp-send" disabled>发送 <Send size={16}/></button>
      </div>
    </footer>
  </section>;
  return <TransferSession key={session.key} port={port} header={header} />;
}

function TransferSession({ port, header }: { port: TransferPort; header: React.ReactNode }) {
  const mounted = useMounted();
  const [revision, refresh] = useState(0);
  const { items, unavailable } = useMessages(port, revision);
  const [text, setText] = useState('');
  const [files, setFiles] = useState<File[]>([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const stream = useRef<HTMLDivElement>(null);
  const photos = useRef<HTMLInputElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const editor = useRef<HTMLTextAreaElement>(null);
  const latest = items.at(-1)?.id;
  useEffect(() => {
    if (stream.current) stream.current.scrollTop = stream.current.scrollHeight;
  }, [latest]);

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
    try { await navigator.clipboard.writeText(value); setError(''); }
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
    {header}
    {(error || unavailable) && <div role="alert">{error || '暂时无法更新，正在重试。'}</div>}
    <div className="tp-stream" ref={stream} role="log" aria-label="互传消息">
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
              {m.mine && <small>{receipts[m.status]}
                {m.status === 'failed' && <button type="button" disabled={busy} onClick={() => submit(m.id)}>重试</button>}
              </small>}
            </div>
          </article>
        </div>;
      })}
    </div>
    <footer>
      <div>
        <button type="button" disabled={busy} aria-label="添加图片" title="添加图片" onClick={() => photos.current?.click()}><Image size={21}/></button>
        <button type="button" disabled={busy} aria-label="添加文件" title="添加文件" onClick={() => picker.current?.click()}><Folder size={21}/></button>
        {[photos, picker].map((ref, i) => <input key={i} ref={ref} type="file" hidden multiple accept={i ? undefined : 'image/*'}
          onChange={e => { if (e.target.files) add(e.target.files); e.target.value = ''; }} />)}
        {files.map((file, i) => <button type="button" className="tp-chip" key={i} disabled={busy}
          aria-label={'移除 ' + file.name} onClick={() => setFiles(files.filter((_, n) => n !== i))}>
          <span>{file.name}</span><X size={15}/>
        </button>)}
      </div>
      <textarea ref={editor} readOnly={busy} value={text} aria-label="消息" placeholder="输入消息，或将文件拖到这里"
        onChange={e => setText(e.target.value)} onKeyDown={e => {
          if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing && e.keyCode !== 229) {
            e.preventDefault(); void submit();
          }
        }} />
      <div><small>Enter 发送 · Shift + Enter 换行</small>
        <button type="button" className="tp-send" disabled={busy} onClick={() => submit()}>发送 <Send size={16}/></button>
      </div>
    </footer>
  </section>;
}
