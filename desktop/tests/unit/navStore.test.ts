import { describe, expect, it } from 'vitest';
import { appCatalog } from '@renderer/app/catalog';
import {
  createInitialNavState,
  getActiveVisit,
  getBackLabel,
  getHighlightedDockSpace,
  transitionNav,
} from '@renderer/app/navStore';

describe('Typed in-memory navigation (04-路由与状态管理 acceptance flow)', () => {
  it('supports writing Dec 15 -> Report -> Dec 1 diary -> back to Report -> Dock to MindSpace Dec 15', () => {
    let nav = createInitialNavState(appCatalog, 'mindspace');

    // 1. Open Dec 15 diary inside MindSpace
    nav = transitionNav(
      nav,
      { type: 'PUSH_TARGET', target: { targetId: 'diary.day', params: { date: '2026-12-15' } } },
      appCatalog,
    );
    expect(getActiveVisit(nav).target).toEqual({
      targetId: 'diary.day',
      params: { date: '2026-12-15' },
    });

    // 2. Switch Dock to Report and move to monthly view
    nav = transitionNav(nav, { type: 'SELECT_SPACE', spaceId: 'report' }, appCatalog);
    nav = transitionNav(
      nav,
      { type: 'REPLACE_TARGET', target: { targetId: 'report.view', params: { period: 'monthly' } } },
      appCatalog,
    );
    expect(nav.activeStackSpace).toBe('report');

    // 3. Open Dec 1 diary from Report: cross-space temp view keeps activeStackSpace='report',
    // while Dock highlight derives from stack top ('mindspace') and Back points to Report.
    nav = transitionNav(
      nav,
      { type: 'PUSH_TARGET', target: { targetId: 'diary.day', params: { date: '2026-12-01' } } },
      appCatalog,
    );
    expect(nav.activeStackSpace).toBe('report');
    expect(getHighlightedDockSpace(nav)).toBe('mindspace');
    expect(getBackLabel(nav, appCatalog)).toBe('回顾中心');
    expect(getActiveVisit(nav).target).toEqual({
      targetId: 'diary.day',
      params: { date: '2026-12-01' },
    });

    // 4. Go back returns to Report monthly view
    nav = transitionNav(nav, { type: 'GO_BACK' }, appCatalog);
    expect(getActiveVisit(nav).target).toEqual({
      targetId: 'report.view',
      params: { period: 'monthly' },
    });

    // 5. Switch Dock back to MindSpace restores Dec 15 diary intact
    nav = transitionNav(nav, { type: 'SELECT_SPACE', spaceId: 'mindspace' }, appCatalog);
    expect(getActiveVisit(nav).target).toEqual({
      targetId: 'diary.day',
      params: { date: '2026-12-15' },
    });
  });

  it('collapses cross-space temp branch cleanly when clicking MindSpace Dock directly', () => {
    let nav = createInitialNavState(appCatalog, 'mindspace');
    nav = transitionNav(
      nav,
      { type: 'PUSH_TARGET', target: { targetId: 'diary.day', params: { date: '2026-12-15' } } },
      appCatalog,
    );
    nav = transitionNav(nav, { type: 'SELECT_SPACE', spaceId: 'report' }, appCatalog);
    nav = transitionNav(
      nav,
      { type: 'PUSH_TARGET', target: { targetId: 'diary.day', params: { date: '2026-12-01' } } },
      appCatalog,
    );

    // Dock currently highlights mindspace; clicking mindspace collapses Report's temp branch
    // and resumes MindSpace's own Dec 15 diary.
    nav = transitionNav(nav, { type: 'SELECT_SPACE', spaceId: 'mindspace' }, appCatalog);
    expect(nav.activeStackSpace).toBe('mindspace');
    expect(getActiveVisit(nav).target).toEqual({
      targetId: 'diary.day',
      params: { date: '2026-12-15' },
    });

    // Returning to Report finds it cleanly parked at its own view (not stuck on Dec 1 diary).
    nav = transitionNav(nav, { type: 'SELECT_SPACE', spaceId: 'report' }, appCatalog);
    expect(getActiveVisit(nav).target.targetId).toBe('report.view');
  });
});
