import { message } from './parts';
import type { Results } from '@bridge/settings';

export const fields = {
  endpoint: 'HTTPS 端点',
  region: '区域',
  bucket: '存储桶',
  prefix: '目录前缀',
  access_key: '访问密钥 ID',
  secret_key: '访问密钥',
};
export const empty = { endpoint: '', region: '', bucket: '', prefix: '', access_key: '', secret_key: '' };

export type Field = keyof typeof fields;
export const keys = Object.keys(fields) as Field[];
const regionHint = '请填写 S3 区域代码，例如 cn-east-1，不能填写中文地区名。';

export function validate(c: typeof empty): [Field, string] | undefined {
  for (const k of keys) {
    if (k !== 'prefix' && !c[k]) return [k, '请填写' + fields[k]];
    if (c[k].length > 1024) return [k, fields[k] + '过长'];
  }
  const origin = /^https:\/\/(?:\[[\da-fA-F:]+\]|[A-Za-z0-9.-]+)(?::(\d{1,5}))?\/?$/.exec(c.endpoint);
  if (!origin || (origin[1] && (+origin[1] < 1 || +origin[1] > 65535))) {
    return ['endpoint', '请填写 HTTPS 服务端点，不含路径、参数或账号信息。'];
  }
  if (!/^[a-z0-9][a-z0-9-]{0,62}$/.test(c.region)) return ['region', regionHint];
  if (!/^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$/.test(c.bucket)) {
    return ['bucket', '桶名需为 3–63 位小写字母、数字、点或短横线，首尾为字母或数字。'];
  }
  if (/^\/|\/$|\/\//.test(c.prefix) || Array.from(c.prefix).some((ch) => ch < ' ' || ch === '\x7f')) {
    return ['prefix', '前缀不能包含控制字符、连续斜杠或首尾斜杠。'];
  }
  for (const k of ['access_key', 'secret_key'] as const) {
    if (/\s/.test(c[k])) return [k, fields[k] + '不能包含空白字符'];
  }
}

export const storageErrors: Record<string, string> = {
  S3_HELLO_FAILED:'Windows Hello 验证未完成，请重试。',
  S3_HELLO_UNAVAILABLE:'本机无法使用 Windows Hello。请检查 Windows 设置中的「账户 → 登录选项」。',
  S3_HELLO_NOT_CONFIGURED:'请先在 Windows 设置的「账户 → 登录选项」中设置 PIN。',
  S3_HELLO_DISABLED:'系统策略已禁用 Windows Hello，请检查登录策略。',
  S3_HELLO_BUSY:'Windows Hello 正在使用中，请关闭其他验证窗口后重试。',
  S3_HELLO_RETRIES:'已达到 Windows Hello 验证次数上限，请稍后重试。',
  S3_HELLO_CANCELLED:'已取消 Windows Hello 验证，本次操作已停止。',
  S3_HELLO_FOCUS:'请将 LifePrism 窗口切到前台后重试。如果刚更新过，请完全退出并重新打开应用。',
  S3_HELLO_TIMEOUT:'Windows Hello 验证已超时，请重新发起操作。',
  S3_RECOVERY_SAVE_FAILED:'无法在本机加密保存恢复密钥。请保留另存的密钥，检查磁盘空间和 Windows 账户权限。',
  S3_RECOVERY_REQUIRED:'本机副本无法解锁。请在「恢复密钥」中使用原密钥，或用本机数据重建。',
  S3_UNLOCK_FAILED:'恢复密钥或附加口令不匹配，也可能是云端密钥文件损坏。请核对旧库解锁选项。',
  S3_CHANGE_STALE:'本次确认与所选操作或密钥不一致。请重新检查本机数据。',
  S3_CHANGE_EXPIRED:'确认已失效。请重新检查本机数据。',
  S3_BINDING_CHANGED:'云端绑定已更改，本次操作已停止。请核对当前存储位置后重新检查。',
  S3_CHANGE_EDITED:'备份后有新的编辑，原绑定和本机记录均已保留。请暂停编辑，再检查本机数据。',
  S3_CHANGE_PRIMARY:'请在原来的主电脑上操作。',
  S3_CHANGE_BUSY:'还有未完成的同步、恢复或设备交接。请先完成并重新检查。',
  S3_BACKUP_FAILED:'本机备份未通过检查，请核对附件和可用空间。原绑定已保留。',
  S3_CHANGE_COPY_CHANGED:'本机备份与迁移副本不一致。请暂停编辑，再检查本机数据。原绑定已保留。',
  S3_CHANGE_SESSIONS:'聊天或文件写入尚未完成。请等回复和保存结束后重试，原绑定已保留。',
  S3_CHANGE_UPLOAD_PENDING:'新库还有记录未上传。请检查存储桶写入权限后重试，原绑定已保留。',
  S3_CHANGE_REMOTE_CHANGED:'校验时云端清单发生变化或无法读回。请确认没有其他程序修改该目录后重试，原绑定已保留。',
  S3_CHANGE_HISTORY:'新库的云端记录不完整或未通过校验。请检查存储桶的读取权限后重试，原绑定已保留。',
  S3_CHANGE_BLOBS:'新库的云端附件缺失或未通过校验。请检查存储空间和附件读写权限后重试，原绑定已保留。',
  S3_CHANGE_INCOMPLETE:'新库尚未通过完整性检查，原绑定已保留。请先完成同步，再重试迁移。',
  S3_VAULT_MISSING:'找不到云端密钥文件。请核对存储桶、目录和读取权限，再重试。',
  S3_VAULT_MISMATCH:'云端密钥文件与本机记录不匹配。请核对存储位置，暂时不要删除或覆盖云端文件。',
  KEY_MATERIAL_MISSING:'找不到本机设备密钥。请确认使用的是原 Windows 账户，再检查恢复密钥。',
  S3_KEY_SAVE_FAILED:'本机未能保存新库的设备密钥。请检查磁盘空间和 Windows 账户权限，原绑定已保留。',
  S3_KEYSTORE_UNAVAILABLE:'无法访问本机的加密存储。请检查 Windows 账户和磁盘权限后重试。',
  S3_CONNECTION_SAVE_FAILED:'无法保存新库的连接设置。请检查本机磁盘空间和写入权限，原绑定已保留。',
  S3_NEW_KEY_MISMATCH:'新恢复密钥未通过校验，原密钥仍有效。请重试。',
  LOCAL_BLOB_MISSING:'本机缺少需要上传的附件，请先从原设备同步完整再重试。',
  SNAPSHOT_SIDE_EFFECTS_PENDING:'还有聊天或文件正在保存。请等保存完成后重试。',
  S3_CHANGE_CLEANUP:'绑定已更改，但清理没有全部完成。请检查旧存储位置。',
  S3_DELETE_UNSAFE:'无法核实旧库全部文件或删除保护。已停止操作，请保留旧库后重试。',
  S3_ROTATION_UNKNOWN:'云端更新结果尚未确认。请恢复网络后查看恢复密钥，确认当前生效的版本。',
  S3_BUCKET_SWITCH_REQUIRES_RESET:
    '当前保险库已绑定存储位置，不能直接更换。请使用原来的端点、区域、桶名和目录。',
  S3_LAN_SELECTED: '当前使用局域网，请先在设备与同步中选择云端。',
  S3_CONFIG_MISMATCH: '连接信息已变化，请重新保存并检测。',
  S3_OPERATION_FAILED: '操作未完成，请检查网络和存储配置。',
  INVALID_S3_TRANSFER: '授权无效或已过期，请检查配对状态后重新授权。',
  INVALID_RECOVERY_KEY: '恢复密钥无效，请核对建库时保存的密钥。',
  S3_NOT_CONFIGURED: '尚未配置对象存储，请先保存连接。',
  INVALID_S3_CONFIG: '连接配置无效，请检查端点、区域代码、桶名和目录前缀。',
  S3_STORAGE_ERROR: '存储服务未完成请求，请检查端点、区域和桶名后重试。',
  S3_UNSUPPORTED: '存储服务不支持本次操作。请检查服务商支持的 S3 功能。',
  S3_READ_ONLY_BUCKET: '当前连接未开放写入。请先检测存储桶，查看检测结果。',
  S3_ACCESS_DENIED: '访问被拒绝，请核对密钥、区域代码和存储桶权限。',
  S3_NOT_FOUND: '未找到存储桶或对象，请核对端点、桶名和目录前缀。',
  S3_TLS_ERROR: 'HTTPS 证书验证失败，请检查端点和证书。',
  S3_REDIRECT_BLOCKED: '服务要求跳转，请检查端点和区域代码是否匹配。',
  S3_AMBIGUOUS_WRITE: '无法确认写入结果，请检查网络和存储服务后重试。',
  S3_TRANSPORT_ERROR: '无法连接存储服务，请检查网络和端点后重试。',
  S3_READBACK_MISMATCH: '写入后读到的内容或版本不一致，请检查存储服务。',
  S3_ETAG_MISMATCH: '读取期间文件版本发生变化，请重新检测。',
  S3_RANGE_INVALID: '分段读取返回了错误的数据范围，请检查存储服务。',
  S3_RESPONSE_TOO_LARGE: '存储服务返回的数据超出预期大小，请核对端点。',
  S3_PRECONDITION_FAILED: '远端文件已存在或已更新，已停止覆盖，请重新同步。',
  S3_CONDITIONAL_CONFLICT: '检测到并发写入，请稍后重新同步。',
};

export function probeMessage(result: Results['s3']): string {
  const issues = result.probe_issues ?? [];
  if (result.probe_mode === 'blocked') {
    const reason = issues.find((code) => storageErrors[code]);
    const stages: Record<string, string> = {
      read: '读取',
      write: '写入',
      range: '分段读取',
      multipart_upload: '分片上传',
      multipart_condition: '分片提交',
      create_condition: '条件创建',
      update_condition: '条件更新',
      race: '并发创建',
    };
    const stage = issues.find((code) => stages[code]);
    return (
      (stage ? stages[stage] : '存储桶') +
      '检测未通过，暂未开放写入。' +
      (reason ? storageErrors[reason] : '请重新检测存储桶，并检查服务配置。')
    );
  }
  if (!result.writable) return '本机处于只读恢复状态，不能发布更改。';
  if (result.probe_mode !== 'compatible') return '支持安全写入';
  const labels: Record<string, string> = {
    create: '同名文件创建',
    race: '并发创建',
    update: '版本更新',
    multipart: '分片上传',
  };
  const missing = issues.filter((code) => labels[code]).map((code) => labels[code]);
  let text = result.enabled ? '基础读写通过，可继续同步。' : '基础读写通过，可继续建库和同步。';
  if (missing.length)
    text += missing.join('、') + '的防覆盖能力有限。并发写入同一文件时可能丢失更改，请避免同时建库或接管。';
  if (issues.includes('range')) text += '分段读取不可用，附件下载可能失败。';
  if (issues.includes('multipart_upload')) text += '分片上传不可用，大附件可能无法同步。';
  return text;
}

export function storageMessage(e: unknown) {
  const reason = message(e);
  const code = Object.keys(storageErrors).find((k) => reason.includes(k));
  return (code && storageErrors[code]) || reason;
}
