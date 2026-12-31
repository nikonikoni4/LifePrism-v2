import { resolve } from 'node:path';
import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { defineConfig } from 'electron-vite';

export default defineConfig(({ mode }) => ({
  main: {
    build: {
      rollupOptions: {
        input: {
          index: resolve(__dirname, 'main/index.ts'),
        },
      },
    },
    resolve: {
      alias: {
        '@bridge': resolve(__dirname, 'bridge'),
      },
    },
  },
  preload: {
    build: {
      rollupOptions: {
        input: {
          index: resolve(__dirname, 'preload/index.ts'),
        },
      },
    },
    resolve: {
      alias: {
        '@bridge': resolve(__dirname, 'bridge'),
      },
    },
  },
  renderer: {
    root: resolve(__dirname, 'renderer'),
    plugins: [react(), tailwindcss()],
    resolve: {
      alias: {
        '@bridge': resolve(__dirname, 'bridge'),
        '@renderer': resolve(__dirname, 'renderer'),
        '@help-content': resolve(__dirname, '..', 'shared', mode === 'help-preview' ? 'HelpPreview' : 'HelpContent'),
      },
    },
    build: {
      rollupOptions: {
        input: {
          index: resolve(__dirname, 'renderer/index.html'),
        },
      },
    },
  },
}));
