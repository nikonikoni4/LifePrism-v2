import { useState } from 'react';
import { ArrowUpRight, Check, ChevronRight, FileText } from 'lucide-react';
import type { RecordAction, RecordTarget, Turn } from '@bridge/chat';
import type { NavTarget } from '@renderer/shared/navigation';
import { recordToolLabels } from '@renderer/shared/recordToolLabels';

export function destination({ source, key, day, type_id }: RecordTarget): NavTarget | null {
  switch (source) {
    case 'diary': return { targetId: 'diary.day', params: { date: day, initialMode: 'read' } };
    case 'mood': return { targetId: 'mindspace.mood', params: { entryId: key, day } };
    case 'custom': return { targetId: 'records.home', params: { typeId: type_id, entryId: key } };
    case 'activity': return { targetId: 'activity.home', params: key
      ? { initialPage: 'review', review: { id: key, day } }
      : { initialPage: 'timeline', day } };
    case 'values': return { targetId: 'mindspace.values', params: { valueId: key } };
    case 'commitment': return { targetId: 'mindspace.commitments', params: { commitmentId: key } };
    default: return null;
  }
}

export interface RecordEvents {
  visit: (target: NavTarget) => void;
  decide: (run: string, id: string, approve: boolean) => Promise<void>;
}

function SourceLinks({ action, visit }: { action: RecordAction; visit: RecordEvents['visit'] }) {
  return action.targets.map((target, index) => {
    const address = destination(target);
    return address && (
      <button className="chat-record-link" type="button" key={index} onClick={() => visit(address)}>
        <span>{target.label}</span>
        <small>{target.day}</small>
        <ArrowUpRight size={14} />
      </button>
    );
  });
}

function Receipt({ action, turn, visit, decide }: RecordEvents & { action: RecordAction; turn: Turn }) {
  const [working, setWorking] = useState(false);
  const [error, setError] = useState('');
  async function resolve(approve: boolean) {
    setWorking(true);
    setError('');
    try {
      await decide(turn.run_id, action.id, approve);
    } catch {
      setError('操作未能确认，请刷新对话并检查记录权限。');
    } finally {
      setWorking(false);
    }
  }
  const pending = action.status === 'pending';
  const labels: Record<string, string> = {
    pending: '待确认', saved: '已保存', unchanged: '无变化', cancelled: '已取消', conflict: '记录已变化，未保存。请重新查询。',
  };
  return (
    <div className="chat-receipt" data-state={action.status}>
      <div className="chat-receipt-title">
        {action.status === 'saved' ? <Check size={15} /> : <FileText size={15} />}
        {labels[action.status]} · {recordToolLabels[action.name]}
      </div>
      {pending && <>
        <p>{action.preview}</p>
        <div className="chat-receipt-buttons">
          <button type="button" className="cs-btn-primary" disabled={working || turn.state === 'running'}
            onClick={() => void resolve(true)}>确认保存</button>
          <button type="button" className="cs-btn-secondary" disabled={working || turn.state === 'running'}
            onClick={() => void resolve(false)}>取消</button>
        </div>
      </>}
      {error && <p role="alert">{error}</p>}
      <SourceLinks action={action} visit={visit} />
    </div>
  );
}

export function RecordActions({ turn, visit, decide }: RecordEvents & { turn: Turn }) {
  const actions = turn.actions ?? [];
  const reads = actions.filter((action) => action.status === 'read');
  return (
    <>
      {reads.length > 0 && (
        <details className="chat-lookups">
          <summary><ChevronRight size={14} />查看相关记录 · {reads.length} 次查询</summary>
          {reads.map((action) => (
            <div key={action.id}>
              <small>{recordToolLabels[action.name]}</small>
              <SourceLinks action={action} visit={visit} />
            </div>
          ))}
        </details>
      )}
      {actions.filter((action) => action.status !== 'read').map((action) => (
        <Receipt key={action.id} action={action} turn={turn} visit={visit} decide={decide} />
      ))}
    </>
  );
}
