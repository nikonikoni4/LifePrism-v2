import { app } from 'electron';
import { existsSync, readFileSync, renameSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { z } from 'zod';
import type { ShellKey, ShellOptions } from '@bridge/settings';
import type { BackendProcessManager } from './backendProcess';

const options = z.strictObject({
  tray: z.boolean(),
  sync: z.boolean(),
  mirror: z.boolean(),
  developer: z.boolean().default(false),
  transfer: z.boolean().default(false),
});

export class ShellPreferences {
  private readonly file: string;
  private values = options.parse({ tray: true, sync: false, mirror: true });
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

  private async persist(value: z.infer<typeof options>) {
    mkdirSync(this.root, { recursive: true });
    writeFileSync(this.file + '.tmp', JSON.stringify(value), { encoding: 'utf8', mode: 0o600 });
    // Windows may briefly hold the file between rapid updates. Keep the old file intact.
    for (let attempt = 0; ; attempt++) {
      try {
        renameSync(this.file + '.tmp', this.file);
        break;
      } catch (error) {
        const code = (error as NodeJS.ErrnoException).code;
        if (attempt >= 3 || (code !== 'EPERM' && code !== 'EBUSY')) throw error;
        await delay(25 * 2 ** attempt);
      }
    }
    this.values = value;
  }

  async update(
    key: ShellKey,
    enabled: boolean,
    backend: BackendProcessManager,
    applyTransfer?: (enabled: boolean) => Promise<void>,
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
      await this.persist({ ...previous, [key]: enabled });
      if (key === 'transfer' && applyTransfer && backend.getStatus().state === 'ready') {
        try {
          await applyTransfer(enabled);
        } catch (error) {
          await this.persist(previous);
          await applyTransfer(previous.transfer).catch(() => {});
          throw error;
        }
      }
      if (key === 'sync' || key === 'mirror') {
        try {
          const ready = await backend.reconfigure(this.values.sync, this.values.mirror);
          if (
            ready.state !== 'ready' ||
            ready.syncEnabled !== this.values.sync ||
            ready.mirrorEnabled !== this.values.mirror
          )
            throw new Error('服务启动失败，已尝试恢复之前的设置');
        } catch (error) {
          await this.persist(previous);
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
