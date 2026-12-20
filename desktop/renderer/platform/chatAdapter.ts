import type { ChatBridge } from '@bridge/chat';
import { getDesktopBridge } from './bridge';

export const chatAdapter: ChatBridge = {
  decision: (command) => getDesktopBridge().chat.decision(command),
  history: (command) => getDesktopBridge().chat.history(command),
  stop: (command) => getDesktopBridge().chat.stop(command),
  send: (command, onProgress) => getDesktopBridge().chat.send(command, onProgress),
  settings: (command) => getDesktopBridge().chat.settings(command),
  saveSettings: (command) => getDesktopBridge().chat.saveSettings(command),
  openAgentDir: (command) => getDesktopBridge().chat.openAgentDir(command),
};
