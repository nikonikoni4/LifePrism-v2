import { useState } from 'react';
import type { Results, SettingsCommand } from '@bridge/settings';
import { requestSettings } from '@renderer/platform/settingsAdapter';
import { Panel, Row, message } from './parts';

type Command = Extract<SettingsCommand, {kind:'s3'}>;
type Action = Command['action'];
const fields = {endpoint:'HTTPS 端点',region:'区域',bucket:'存储桶',prefix:'目录前缀',access_key:'访问密钥 ID',secret_key:'访问密钥'};
const empty = {endpoint:'',region:'',bucket:'',prefix:'',access_key:'',secret_key:''};

export function ObjectStorage({status, peers, refresh}:{
  status: Results['s3'] | undefined; peers: Results['peers']; refresh: () => Promise<unknown>;
}) {
  const [config,setConfig] = useState(empty);
  const [recovery,setRecovery] = useState('');
  const [password,setPassword] = useState('');
  const [issued,setIssued] = useState('');
  const [ticket,setTicket] = useState('');
  const [backup,setBackup] = useState('');
  const [peer,setPeer] = useState('');
  const [credentials,setCredentials] = useState(false);
  const [decryption,setDecryption] = useState(false);
  const [busy,setBusy] = useState(false);
  const [notice,setNotice] = useState('');
  const [confirm,setConfirm] = useState<Action>();
  const auth = {recovery_key:recovery, passphrase:password};

  async function run(action:Action,data:Command['data']={}) {
    setBusy(true);
    setConfirm(undefined);
    setNotice('');
    try {
      const result = await requestSettings({kind:'s3',action,data});
      if (action==='recovery-key' && result.recovery_key) setIssued(result.recovery_key);
      if (result.ticket) setTicket(result.ticket);
      if (result.backup_id) setBackup(result.backup_id);
      if (action==='config') setConfig(empty);
      setNotice(action==='lan-config-transfer'?'请在所选 iPhone 上于两分钟内领取':action==='probe'?(result.writable?'支持安全写入':'仅可读取，请检查存储桶能力'):action==='restore-backup'?'已恢复至独立目录，当前数据未变更':'操作完成');
      await refresh();
    } catch(error) {setNotice(message(error));}
    finally {
      setBusy(false);
      if (action!=='recovery-key') {setRecovery(''); setPassword('');}
    }
  }

  function button(label:string,action:Action,data:Command['data']={},sensitive=false) {
    return <button type="button" onClick={()=>{
      if (sensitive && confirm!==action) setConfirm(action);
      else void run(action,data);
    }}>{confirm===action?'确认'+label:label}</button>;
  }

  return <Panel title="对象存储" action={status?.enabled && <button disabled={busy} onClick={()=>void run('sync')}>立即同步</button>}>
    {issued && <div role="alert"><strong>请离线保存恢复密钥，仅显示一次</strong>
      <p><code>{issued}</code></p><button disabled={busy} onClick={()=>{
        const key=issued;
        setIssued('');
        void run('init',{passphrase:password,recovery_key:key});
      }}>已安全保存</button>
      <button onClick={()=>{setIssued('');setPassword('');}}>取消建库</button></div>}
    {status?.enabled && <>
      <Row label={status.halt || status.paused ? '自动同步已暂停' : '优先使用对象存储'}
        description={'待发布 '+status.pending+' 条 · 已发布至 '+status.pushed+' · '+(status.writable?'可写':'只读')}>
        <label><input type="checkbox" checked={status.auto} disabled={busy} onChange={e=>void run('auto',{auto:e.target.checked})}/> 自动同步</label>
      </Row>
      <Row label={status.backup==='backup_complete'?'备份已验证':'备份尚未完整验证'}
        description={'最近验证 '+(status.verified_at?new Date(status.verified_at).toLocaleString():'暂无')+' · 缺失 '+status.missing+' · 损坏 '+status.corrupt}>
        {button('验证备份','backup-verify')}
      </Row>
      {status.freeze!=='none' && <p>发布已冻结 · {status.freeze}</p>}
      {status.restore!=='none' && status.restore!=='idle' && <p>正在恢复 · {status.restore}</p>}
    </>}
    <fieldset disabled={busy || Boolean(issued)}>
      <details>
        <summary>连接与加密设置</summary>
        <p>记录和附件端到端加密。存储商仍可看到请求时间、频率和大小。</p>
        {(Object.keys(fields) as (keyof typeof fields)[]).map(k=><Row key={k} label={fields[k]}>
          <input aria-label={fields[k]} type={k.endsWith('key')?'password':'text'} autoComplete="off" value={config[k]} onChange={e=>setConfig({...config,[k]:e.target.value})}/>
        </Row>)}
        {button('保存连接','config',config)} {button('检测存储桶','probe')}
      </details>
      <details>
        <summary>保险库与恢复</summary>
        <Row label="恢复密钥"><input aria-label="恢复密钥" type="password" autoComplete="off" value={recovery} onChange={e=>setRecovery(e.target.value)}/></Row>
        <Row label="附加口令（可选）"><input aria-label="附加口令" type="password" autoComplete="off" value={password} onChange={e=>setPassword(e.target.value)}/></Row>
        {!status?.enabled && <>{status && status.state!=='UNCONFIGURED' ? button('继续建库','init',auth,true) : button('新建保险库','recovery-key',{},true)} {button('只读加入','join',auth,true)}</>}
        <Row label="远端历史">{button('发布快照','snapshot')} {button('恢复快照','restore',{},true)}</Row>
        <Row label="合并前备份">{button('创建本地备份','pre-merge-backup')}</Row>
        <Row label="备份编号"><input aria-label="备份编号" value={backup} onChange={e=>setBackup(e.target.value)}/>{button('恢复到独立目录','restore-backup',{backup_id:backup})}</Row>
        <Row label="退服票据"><textarea aria-label="退服票据" value={ticket} onChange={e=>setTicket(e.target.value)}/></Row>
        {button('冻结本机发布','prepare-retirement',{},true)} {button('取消冻结','cancel-retirement',auth,true)}
        {button('确认已退服','complete-retirement')} {button('隔离差异并重新加入','rejoin',{},true)}
        {button('继续交接','resume-handover',auth,true)}
        {button('接任主电脑','handover',{...auth,ticket},true)} {button('退服手机','retire-mobile',{...auth,ticket},true)}
        <p>紧急接管会撤销旧主电脑，旧电脑未发布的记录可能无法恢复。</p>
        {button('紧急接管','emergency-handover',auth,true)}
      </details>
      {status?.enabled && peers.length>0 && <details>
        <summary>发送配置到 iPhone</summary>
        <select aria-label="接收设备" value={peer} onChange={e=>{setPeer(e.target.value);setCredentials(false);setDecryption(false);setConfirm(undefined);}}>
          <option value="">选择已配对设备</option>
          {peers.map(p=><option key={p.peer_id} value={p.peer_id}>{p.display_name}</option>)}
        </select>
        <Row label="包含存储访问凭据"><input aria-label="包含存储访问凭据" type="checkbox" checked={credentials} onChange={e=>{setCredentials(e.target.checked);setConfirm(undefined);}}/></Row>
        <Row label="允许解密全部历史" description="需在保险库设置输入恢复密钥。恢复密钥留在本机。"><input aria-label="允许解密全部历史" type="checkbox" checked={decryption} onChange={e=>{setDecryption(e.target.checked);setConfirm(undefined);}}/></Row>
        {peer && <>{button('授权一次','lan-config-transfer',{peer_id:peer,credentials,decryption,...(decryption?auth:{})},true)}
        {button('撤回授权','revoke-transfer',{peer_id:peer})}</>}
      </details>}
    </fieldset>
    {(notice || busy) && <p aria-live="polite">{busy?'正在处理…':notice}</p>}
  </Panel>;
}
