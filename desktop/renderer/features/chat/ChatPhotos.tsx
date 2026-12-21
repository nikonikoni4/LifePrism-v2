import { useEffect, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, X } from 'lucide-react';
import { buildMediaContentUrl } from '@renderer/features/media';

export type Photo = { id: string; url: string };

export async function preparePhoto(file: File): Promise<Photo> {
  if (!/^image\/(?:png|webp|jpeg|avif|gif|bmp)$/i.test(file.type) || file.size > 32 * 1024 * 1024) {
    throw new Error('请选用 32 MiB 内的常用图片格式');
  }
  const bitmap = await createImageBitmap(file);
  try {
    const scale = Math.min(1, 2048 / Math.max(bitmap.width, bitmap.height));
    const surface = new OffscreenCanvas(Math.max(1, Math.round(bitmap.width * scale)),
      Math.max(1, Math.round(bitmap.height * scale)));
    const context = surface.getContext('2d');
    if (!context) throw new Error();
    context.fillStyle = 'white';
    context.fillRect(0, 0, surface.width, surface.height);
    context.drawImage(bitmap, 0, 0, surface.width, surface.height);
    for (const quality of [0.88, 0.72, 0.55]) {
      const blob = await surface.convertToBlob({ type: 'image/jpeg', quality });
      if (blob.size > 3 * 1024 * 1024 || blob.type !== 'image/jpeg') continue;
      const url = await new Promise<string>((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(String(reader.result));
        reader.onerror = reject;
        reader.readAsDataURL(blob);
      });
      return { id: crypto.randomUUID(), url };
    }
    throw new Error();
  } finally { bitmap.close(); }
}

function Thumbnail({ url, number, open }: { url: string; number: number; open: () => void }) {
  const [missing, setMissing] = useState(false);
  const [attempt, retry] = useState(0);
  useEffect(() => {
    if (!missing || attempt >= 6) return;
    const timer = window.setTimeout(() => { retry(n => n + 1); setMissing(false); }, 5000);
    return () => window.clearTimeout(timer);
  }, [missing, attempt]);
  return <button type="button" className="chat-thumbnail"
    aria-label={missing ? '重新加载图片' : '预览图片 ' + number}
    onClick={() => missing ? setMissing(false) : open()}>
    {missing ? '待同步' : <img src={url} loading="lazy" alt="" onError={() => setMissing(true)} />}
  </button>;
}

export function ChatPhotos({ photos, remove }: { photos: Photo[]; remove?: (id: string) => void }) {
  const [current, setCurrent] = useState<string | null>(null);
  const index = photos.findIndex(p => p.id === current);
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    const node = dialog.current;
    if (index >= 0 && node && !node.open) node.showModal();
  }, [index]);
  if (!photos.length) return null;
  const move = (step: number) => setCurrent(photos[(index + step + photos.length) % photos.length]!.id);
  return <div className="chat-photos">
    {photos.map((photo, n) => <div key={photo.id}>
      <Thumbnail url={photo.url} number={n + 1} open={() => setCurrent(photo.id)} />
      {remove && <button type="button" className="chat-remove-photo" aria-label={'移除图片 ' + (n + 1)}
        onClick={() => remove(photo.id)}><X size={12} /></button>}
    </div>)}
    {index >= 0 && <dialog ref={dialog} aria-label="图片预览" className="chat-photo-view"
      onClose={() => setCurrent(null)} onKeyDown={e => {
        e.stopPropagation();
        if (e.key === 'ArrowLeft') move(-1);
        if (e.key === 'ArrowRight') move(1);
      }}>
      <img src={photos[index]!.url} alt={'图片 ' + (index + 1)} />
      <div>
        {photos.length > 1 && <button type="button" onClick={() => move(-1)} aria-label="上一张"><ChevronLeft /></button>}
        <span>{index + 1} / {photos.length}</span>
        {photos.length > 1 && <button type="button" onClick={() => move(1)} aria-label="下一张"><ChevronRight /></button>}
        {remove && <button type="button" onClick={() => { remove(photos[index]!.id); setCurrent(null); }}>移除</button>}
        <button type="button" onClick={() => setCurrent(null)}>关闭</button>
      </div>
    </dialog>}
  </div>;
}

export function SentPhotos({ generation, ids }: { generation: number; ids: string[] }) {
  return <ChatPhotos photos={ids.map(id => ({ id, url: buildMediaContentUrl(generation, id) }))} />;
}
