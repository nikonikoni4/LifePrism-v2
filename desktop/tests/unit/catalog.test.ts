import React from 'react';
import { describe, expect, it } from 'vitest';
import {
  appCatalog,
  buildAndValidateCatalog,
  DEFAULT_DOCK_ENTRIES,
  REGISTERED_MODULES,
} from '@renderer/app/catalog';
import type { ModuleDeclaration, PageComponentProps } from '@renderer/shared/navigation';

const DummyPage: React.FC<PageComponentProps> = () => null;

describe('App static catalog assembly and validation', () => {
  it('validates the live desktop catalog with all 7 Dock spaces and targets', () => {
    expect(appCatalog.dockEntries).toHaveLength(7);
    expect(appCatalog.targetsById.get('habits.home')?.ownerSpace).toBe('habits');
    expect(appCatalog.targetsById.has('mindspace.entry')).toBe(true);
    expect(appCatalog.targetsById.has('diary.day')).toBe(true);
    expect(appCatalog.targetsById.get('diary.day')?.ownerSpace).toBe('mindspace');
  });

  it('rejects duplicate targetId declarations', () => {
    const dup: ModuleDeclaration = {
      moduleId: 'dup-diary',
      targets: [
        {
          targetId: 'diary.day',
          ownerSpace: 'mindspace',
          title: '重复日记',
          component: DummyPage,
        },
      ],
    };
    expect(() =>
      buildAndValidateCatalog([...REGISTERED_MODULES, dup], DEFAULT_DOCK_ENTRIES),
    ).toThrow(/Duplicate targetId/);
  });

  it('rejects Dock entries pointing to unregistered default targets', () => {
    expect(() =>
      buildAndValidateCatalog(
        REGISTERED_MODULES.filter((m) => m.moduleId !== 'space-home'),
        DEFAULT_DOCK_ENTRIES,
      ),
    ).toThrow(/unregistered target/);
  });
});
