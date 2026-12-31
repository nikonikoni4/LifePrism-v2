import React from 'react';
import ReactDOM from 'react-dom/client';
import { QueryClientProvider } from '@tanstack/react-query';
import './styles/tokens.css';
import { HelpProvider } from './shared/help/Help';
import { bundledHelp, helpPreview } from './shared/help/bundled';
import { AppShell } from './app/AppShell';
import { createAppQueryClient } from './app/queryClient';

const queryClient = createAppQueryClient();

ReactDOM.createRoot(document.getElementById('root')!).render(
  <React.StrictMode>
    <QueryClientProvider client={queryClient}>
      <HelpProvider topics={bundledHelp} preview={helpPreview}>
        <AppShell />
      </HelpProvider>
    </QueryClientProvider>
  </React.StrictMode>,
);
