import { lazy } from 'react';

export const RecordsPage = lazy(() => import('./RecordsPage'));
export { useRecords } from './api';
export { Sparkline } from './Sparkline';
