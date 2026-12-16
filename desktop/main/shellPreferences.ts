import { app } from 'electron';
import { existsSync, readFileSync, renameSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { z } from 'zod';
import type { ShellOptions } from '@bridge/settings';
import type { BackendProcessManager } from './backendProcess';

const options = z.strictObject({ tray: z.boolean(), sync: z.boolean(), mirror: z.boolean() });

export class ShellPreferences {
  private readonly file: string;
  private values = { tray: true, sync: false, mirror: true };
  private pending = false;

  constructor(
    private readonly root: string,
    private readonly packaged: boolean,
  ) {
    this.file = join(root, 'shell-preferences.json');
    if (existsSync(this.file)) {
      try {
        this.values = options.parse(JSON.parse(readFileSync(this.file, 'utf8')));
      } catch {
        console.warn('无法读取桌面偏好，使用默认设置');
      }
    }
  }

  get flags() {
    return { ...this.values };
  }

  read(): ShellOptions {
    const canAutostart = this.packaged && process.platform === 'win32';
    return {
      ...this.values,
      canAutostart,
      autostart: canAutostart && app.getLoginItemSettings().openAtLogin,
    };
  }

  private persist(value: z.infer<typeof options>) {
    mkdirSync(this.root, { recursive: true });
    writeFileSync(this.file + '.tmp', JSON.stringify(value), { encoding: 'utf8', mode: 0o600 });
    renameSync(this.file + '.tmp', this.file);
    this.values = value;
  }

  async update(
    key: 'sync' | 'mirror' | 'tray' | 'autostart',
    enabled: boolean,
    backend: BackendProcessManager,
  ): Promise<ShellOptions> {
    if (this.pending) throw new Error('正在应用设置，请稍后重试');
    if (key === 'autostart') {
      if (!this.read().canAutostart) throw new Error('开机自启仅在 Windows 安装版中可用');
      app.setLoginItemSettings({ openAtLogin: enabled });
      if (this.read().autostart !== enabled) throw new Error('系统未接受开机自启设置');
      return this.read();
    }
    const previous = this.flags;
    if (previous[key] === enabled) return this.read();
    this.pending = true;
    try {
      this.persist({ ...previous, [key]: enabled });
      if (key !== 'tray') {
        try {
          const ready = await backend.reconfigure(this.values.sync, this.values.mirror);
          if (
            ready.state !== 'ready' ||
            ready.syncEnabled !== this.values.sync ||
            ready.mirrorEnabled !== this.values.mirror
          )
            throw new Error('服务启动失败，已尝试恢复之前的设置');
        } catch (error) {
          this.persist(previous);
          await backend.reconfigure(previous.sync, previous.mirror);
          throw error;
        }
      }
      return this.read();
    } finally {
      this.pending = false;
    }
  }
}
