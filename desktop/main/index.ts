import { randomUUID } from 'node:crypto';
import { ShellPreferences } from './shellPreferences';
import { existsSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  app,
  BrowserWindow,
  dialog,
  Menu,
  nativeImage,
  powerMonitor,
  session,
  Tray,
} from 'electron';
import { IPC_EVENTS } from '@bridge/channels';
import type { BackendStatusDto, DataChangeEventDto } from '@bridge/types';
import { BackendProcessManager } from './backendProcess';
import { EmergencyDraftStore } from './draftStore';
import { registerIpcHandlers, type RegisteredWindowMeta } from './ipcHandlers';
import { LocalApiClient } from './localApiClient';
import { installMediaProtocolHandler, registerMediaProtocolPrivileges } from './mediaProtocol';
import { canonicalPathKey, resolveDesktopPathPolicy } from './pathPolicy';

registerMediaProtocolPrivileges();

function resolveRepoRoot(): string {
  // Compiled main lives at desktop/out/main/index.js -> repo root is 3 levels up.
  const candidates = [
    resolve(__dirname, '..', '..', '..'),
    resolve(process.cwd(), '..'),
    process.cwd(),
  ];
  for (const dir of candidates) {
    if (existsSync(join(dir, 'backend', 'pyproject.toml'))) {
      return dir;
    }
  }
  return resolve(__dirname, '..', '..', '..');
}

const isDev = !app.isPackaged;
const repoRoot = resolveRepoRoot();
const resolvedPaths = resolveDesktopPathPolicy({
  isPackaged: app.isPackaged,
  repoRoot,
  defaultPackagedUserData: app.getPath('userData'),
});

// Enforce isolated Electron userData BEFORE single-instance lock, draftStore, or backend spawn.
if (resolvedPaths.mode !== 'packaged') {
  app.setPath('userData', resolvedPaths.userDataDir);
}

const singleInstanceLock = app.requestSingleInstanceLock();
if (!singleInstanceLock) {
  app.quit();
}

const rendererIndexHtmlPath = join(__dirname, '..', 'renderer', 'index.html');
const expectedRendererHtmlKey = canonicalPathKey(rendererIndexHtmlPath);
const devServerOrigin = (() => {
  const raw = isDev ? process.env.ELECTRON_RENDERER_URL?.trim() : undefined;
  if (!raw) return null;
  try {
    const parsed = new URL(raw);
    if (
      (parsed.protocol === 'http:' || parsed.protocol === 'https:') &&
      (parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1')
    ) {
      return parsed.origin;
    }
  } catch {
    // Ignore malformed dev URL
  }
  return null;
})();

function isTrustedAppUrl(rawUrl: string): boolean {
  if (!rawUrl) return false;
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return false;
  }
  if (devServerOrigin && parsed.origin === devServerOrigin) {
    return true;
  }
  if (parsed.protocol === 'file:') {
    try {
      const targetPath = fileURLToPath(parsed);
      return canonicalPathKey(targetPath) === expectedRendererHtmlKey;
    } catch {
      return false;
    }
  }
  return false;
}

let mainWindow: BrowserWindow | null = null;
let tray: Tray | null = null;
let isReallyQuitting = false;
let quitInProgress = false;
let trayHideNotified = false;
const windowsByWebContentsId = new Map<number, RegisteredWindowMeta>();
const pendingQuitResolvers = new Map<string, (result: { ok: boolean; reason?: string }) => void>();

function createTrayIcon(): Electron.NativeImage {
  // Compact 16x16 archival gold/ink emblem SVG rendered as data URL (zero external asset fragility).
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 32 32">
    <rect width="32" height="32" rx="8" fill="#2E2923"/>
    <circle cx="16" cy="16" r="9.5" fill="none" stroke="#C5A36A" stroke-width="2"/>
    <circle cx="16" cy="16" r="4" fill="#F5F2EA"/>
  </svg>`;
  const dataUrl = `data:image/svg+xml;base64,${Buffer.from(svg, 'utf-8').toString('base64')}`;
  return nativeImage.createFromDataURL(dataUrl).resize({ width: 16, height: 16 });
}

function broadcastBackendStatus(status: BackendStatusDto): void {
  if (status.state === 'ready' && preferences.flags.transfer) {
    void apiClient.setTransferEnabled(true).catch(() => console.warn('文件传输启动失败'));
  }
  for (const meta of windowsByWebContentsId.values()) {
    if (!meta.window.isDestroyed()) {
      meta.window.webContents.send(IPC_EVENTS.BACKEND_STATUS_CHANGED, status);
    }
  }
}

function broadcastDataChange(event: DataChangeEventDto): void {
  for (const meta of windowsByWebContentsId.values()) {
    if (!meta.window.isDestroyed()) {
      meta.window.webContents.send(IPC_EVENTS.DATA_CHANGED, event);
    }
  }
}

function notifyFocusRevalidate(): void {
  if (mainWindow && !mainWindow.isDestroyed() && mainWindow.isVisible()) {
    mainWindow.webContents.send(IPC_EVENTS.WINDOW_FOCUS_REVALIDATE);
  }
}

const preferences = new ShellPreferences(
  resolvedPaths.userDataDir,
  resolvedPaths.mode === 'packaged',
);
const backend = new BackendProcessManager({
  repoRoot,
  dataDir: resolvedPaths.dataDir,
  enableSyncHost: preferences.flags.sync,
  enableDiaryMirror: preferences.flags.mirror,
  onStatusChange: broadcastBackendStatus,
});
const apiClient = new LocalApiClient(backend);
const draftStore = new EmergencyDraftStore(resolvedPaths.draftsDir);

function showMainWindow(): void {
  if (!mainWindow || mainWindow.isDestroyed()) {
    createMainWindow();
    return;
  }
  if (mainWindow.isMinimized()) {
    mainWindow.restore();
  }
  mainWindow.show();
  mainWindow.focus();
  notifyFocusRevalidate();
}

function installSecurityPolicies(): void {
  // Default-deny all browser permission requests & checks (camera, mic, geolocation, notifications, etc.).
  session.defaultSession.setPermissionRequestHandler((_webContents, _permission, callback) => {
    callback(false);
  });
  session.defaultSession.setPermissionCheckHandler(() => false);

  const devWsOrigin = devServerOrigin ? devServerOrigin.replace(/^http/, 'ws') : null;
  const cspValue = devServerOrigin
    ? `default-src 'self'; script-src 'self' 'unsafe-inline' ${devServerOrigin}; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: lifeprism-media:; media-src 'self' blob: lifeprism-media:; font-src 'self' data:; connect-src 'self' ${devServerOrigin} ${devWsOrigin ?? ''} lifeprism-media:; object-src 'none'; base-uri 'self'; frame-ancestors 'none';`
    : "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: lifeprism-media:; media-src 'self' blob: lifeprism-media:; font-src 'self' data:; connect-src 'self' lifeprism-media:; object-src 'none'; base-uri 'self'; frame-ancestors 'none';";

  session.defaultSession.webRequest.onHeadersReceived((details, callback) => {
    if (!isTrustedAppUrl(details.url)) {
      callback({ responseHeaders: details.responseHeaders });
      return;
    }
    callback({
      responseHeaders: {
        ...details.responseHeaders,
        'Content-Security-Policy': [cspValue],
      },
    });
  });
}

function createMainWindow(): BrowserWindow {
  const win = new BrowserWindow({
    width: 1280,
    height: 820,
    minWidth: 720,
    minHeight: 560,
    backgroundColor: '#F5F2EA',
    title: 'LifePrism',
    show: false,
    webPreferences: {
      preload: join(__dirname, '..', 'preload', 'index.js'),
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      webSecurity: true,
      backgroundThrottling: true,
    },
  });

  // BrowserWindow.webContents is no longer accessible in the closed event.
  const webContentsId = win.webContents.id;
  windowsByWebContentsId.set(webContentsId, { window: win, purpose: 'main' });

  win.once('ready-to-show', () => {
    win.show();
  });

  // Security guardrails: deny arbitrary popups & untrusted navigations.
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', (event, targetUrl) => {
    if (isTrustedAppUrl(targetUrl)) {
      return;
    }
    event.preventDefault();
  });

  win.on('focus', () => {
    notifyFocusRevalidate();
  });

  win.on('close', (event) => {
    if (isReallyQuitting) {
      return;
    }
    event.preventDefault();
    if (tray !== null && preferences.flags.tray) {
      win.hide();
      if (!trayHideNotified) {
        trayHideNotified = true;
        tray.displayBalloon?.({
          title: 'LifePrism 仍在托盘运行',
          content: '主窗口已隐藏到系统托盘以保留写作现场，右键托盘图标可彻底退出。',
        });
      }
      return;
    }
    // Even if tray initialization failed, intercept window close so quit-flush ALWAYS executes before destruction.
    void initiateGracefulQuit();
  });

  win.on('closed', () => {
    windowsByWebContentsId.delete(webContentsId);
    if (mainWindow === win) {
      mainWindow = null;
    }
  });

  if (devServerOrigin && process.env.ELECTRON_RENDERER_URL) {
    void win.loadURL(process.env.ELECTRON_RENDERER_URL);
  } else {
    void win.loadFile(rendererIndexHtmlPath);
  }

  mainWindow = win;
  return win;
}

function setupTray(): void {
  try {
    tray = new Tray(createTrayIcon());
    tray.setToolTip('LifePrism · Personal Memory');
    const contextMenu = Menu.buildFromTemplate([
      { label: '打开 LifePrism', click: () => showMainWindow() },
      {
        label: '重启本地服务',
        click: () => {
          void backend.restart();
        },
      },
      { type: 'separator' },
      {
        label: '退出 LifePrism',
        click: () => {
          void initiateGracefulQuit();
        },
      },
    ]);
    tray.setContextMenu(contextMenu);
    tray.on('click', () => showMainWindow());
    tray.on('double-click', () => showMainWindow());
  } catch {
    // If tray creation fails, window close still routes through initiateGracefulQuit().
    tray = null;
  }
}

async function flushRendererDraftsBeforeQuit(): Promise<{ ok: boolean; reason?: string }> {
  if (!mainWindow || mainWindow.isDestroyed()) {
    return { ok: true };
  }
  const requestId = randomUUID();
  return new Promise<{ ok: boolean; reason?: string }>((resolvePromise) => {
    const timer = setTimeout(() => {
      pendingQuitResolvers.delete(requestId);
      resolvePromise({
        ok: false,
        reason: '等待窗口保存未提交草稿超时，为防止数据丢失已取消退出',
      });
    }, 6_000);

    pendingQuitResolvers.set(requestId, (res) => {
      clearTimeout(timer);
      pendingQuitResolvers.delete(requestId);
      resolvePromise(res);
    });

    try {
      if (mainWindow?.webContents.isDestroyed()) {
        clearTimeout(timer);
        pendingQuitResolvers.delete(requestId);
        resolvePromise({ ok: false, reason: '主窗口渲染进程不可用，无法确认草稿保存状态' });
        return;
      }
      mainWindow?.webContents.send(IPC_EVENTS.WINDOW_FLUSH_BEFORE_QUIT, { requestId });
    } catch {
      clearTimeout(timer);
      pendingQuitResolvers.delete(requestId);
      resolvePromise({ ok: false, reason: '向窗口发送退出前保护指令失败，已取消退出' });
    }
  });
}

async function initiateGracefulQuit(): Promise<void> {
  if (quitInProgress) return;
  quitInProgress = true;
  try {
    const flushResult = await flushRendererDraftsBeforeQuit();
    if (!flushResult.ok) {
      if (mainWindow && !mainWindow.isDestroyed()) {
        showMainWindow();
        void dialog.showMessageBox(mainWindow, {
          type: 'warning',
          title: '尚有未保护的日记草稿',
          message: '未能确认所有未提交草稿已安全落盘，已取消本次退出。',
          detail: flushResult.reason ?? '请回到编辑器检查保存状态或重试后再退出。',
          buttons: ['回到应用'],
        });
      }
      quitInProgress = false;
      return;
    }

    isReallyQuitting = true;
    await backend.stop();
    if (tray) {
      tray.destroy();
      tray = null;
    }
    app.quit();
  } catch (err) {
    // Never silently destroy data on unexpected flush error: keep window open so user can retry.
    if (mainWindow && !mainWindow.isDestroyed() && !isReallyQuitting) {
      showMainWindow();
      void dialog.showMessageBox(mainWindow, {
        type: 'error',
        title: '退出保护过程发生异常',
        message: '退出前未能完成草稿保护，窗口已保持打开。',
        detail: err instanceof Error ? err.message : '请检查当前编辑内容后再试。',
        buttons: ['知道了'],
      });
      quitInProgress = false;
      return;
    }
    isReallyQuitting = true;
    await backend.stop().catch(() => {});
    app.quit();
  }
}

app.on('second-instance', () => {
  showMainWindow();
});

app.on('before-quit', (event) => {
  if (!isReallyQuitting) {
    event.preventDefault();
    void initiateGracefulQuit();
  }
});

app.on('window-all-closed', () => {
  if (isReallyQuitting || tray === null) {
    void initiateGracefulQuit();
  }
});

void app.whenReady().then(async () => {
  installSecurityPolicies();
  installMediaProtocolHandler(backend);

  registerIpcHandlers({
    userDataDir: resolvedPaths.userDataDir,
    preferences,
    backend,
    apiClient,
    draftStore,
    getWindowMeta: (id) => windowsByWebContentsId.get(id) ?? null,
    isTrustedFrameUrl: isTrustedAppUrl,
    broadcastDataChange,
    onQuitConfirmed: (requestId, ok, reason) => {
      const resolver = pendingQuitResolvers.get(requestId);
      if (resolver) {
        resolver({ ok, reason });
      }
    },
  });

  setupTray();
  createMainWindow();

  powerMonitor.on('resume', () => {
    notifyFocusRevalidate();
    if (backend.getStatus().state === 'ready') {
      void apiClient.settings({ kind: 'network' }).catch(() => {});
    }
  });

  await backend.start();
});
