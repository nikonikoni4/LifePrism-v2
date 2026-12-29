import { create } from 'zustand';
import type { NavTarget, NavVisit, SpaceId } from '@renderer/shared/navigation';
import type { AppCatalog } from './catalog';

export interface NavState {
  activeStackSpace: SpaceId;
  spaceStacks: Record<SpaceId, NavVisit[]>;
  nextVisitSeq: number;
}

export type NavAction =
  | { type: 'SELECT_SPACE'; spaceId: SpaceId }
  | { type: 'PUSH_TARGET'; target: NavTarget }
  | { type: 'REPLACE_TARGET'; target: NavTarget }
  | { type: 'GO_BACK' };

function makeVisit(
  seq: number,
  target: NavTarget,
  catalog: AppCatalog,
): NavVisit {
  const decl = catalog.targetsById.get(target.targetId);
  if (!decl) {
    throw new Error(`Unknown navigation target: ${target.targetId}`);
  }
  return {
    visitId: `v-${seq}`,
    target,
    ownerSpace: decl.ownerSpace,
  };
}

function sameTarget(a: NavTarget, b: NavTarget): boolean {
  return a.targetId === b.targetId && JSON.stringify(a.params) === JSON.stringify(b.params);
}

/**
 * Strip any cross-space temporary branch visits from the top of `stack` that do not belong
 * to `stackOwnerSpace`, leaving the origin space parked right where the user branched from.
 */
function collapseTempBranch(stack: readonly NavVisit[], stackOwnerSpace: SpaceId): NavVisit[] {
  const copy = [...stack];
  while (copy.length > 1) {
    const top = copy[copy.length - 1];
    if (!top || top.ownerSpace === stackOwnerSpace) {
      break;
    }
    copy.pop();
  }
  return copy;
}

export function createInitialNavState(
  catalog: AppCatalog,
  initialSpace: SpaceId = 'mindspace',
): NavState {
  const spaces: SpaceId[] = ['home', 'habits', 'report', 'mindspace', 'records', 'activity', 'settings'];
  let seq = 1;
  const stacks = {} as Record<SpaceId, NavVisit[]>;
  for (const spaceId of spaces) {
    const dock = catalog.dockBySpaceId.get(spaceId);
    if (dock) {
      stacks[spaceId] = [makeVisit(seq, dock.defaultTarget, catalog)];
      seq += 1;
    } else {
      stacks[spaceId] = [];
    }
  }
  return {
    activeStackSpace: initialSpace,
    spaceStacks: stacks,
    nextVisitSeq: seq,
  };
}

export function getActiveVisit(state: NavState): NavVisit {
  const stack = state.spaceStacks[state.activeStackSpace];
  const top = stack[stack.length - 1];
  if (!top) {
    throw new Error(`Active space stack "${state.activeStackSpace}" is unexpectedly empty`);
  }
  return top;
}

export function getHighlightedDockSpace(state: NavState): SpaceId {
  return getActiveVisit(state).ownerSpace;
}

export function getBackLabel(state: NavState, catalog: AppCatalog): string | null {
  const stack = state.spaceStacks[state.activeStackSpace];
  if (stack.length <= 1) return null;
  const prev = stack[stack.length - 2];
  if (!prev) return null;
  return catalog.targetsById.get(prev.target.targetId)?.title ?? '上一页';
}

export function transitionNav(state: NavState, action: NavAction, catalog: AppCatalog): NavState {
  if (action.type === 'SELECT_SPACE') {
    const currentStack = state.spaceStacks[state.activeStackSpace];
    const currentTop = currentStack[currentStack.length - 1];
    const isInTempBranch = Boolean(currentTop && currentTop.ownerSpace !== state.activeStackSpace);

    const nextStacks: Record<SpaceId, NavVisit[]> = { ...state.spaceStacks };
    if (isInTempBranch) {
      nextStacks[state.activeStackSpace] = collapseTempBranch(currentStack, state.activeStackSpace);
    }

    // If clicking the same space without a temp branch, preserve its current stack without reset.
    if (action.spaceId === state.activeStackSpace && !isInTempBranch) {
      return state;
    }

    let nextSeq = state.nextVisitSeq;
    const targetStack = nextStacks[action.spaceId];
    if (targetStack.length === 0) {
      const dock = catalog.dockBySpaceId.get(action.spaceId);
      if (dock) {
        nextStacks[action.spaceId] = [makeVisit(nextSeq, dock.defaultTarget, catalog)];
        nextSeq += 1;
      }
    }

    return {
      activeStackSpace: action.spaceId,
      spaceStacks: nextStacks,
      nextVisitSeq: nextSeq,
    };
  }

  if (action.type === 'PUSH_TARGET') {
    const currentStack = state.spaceStacks[state.activeStackSpace];
    const top = currentStack[currentStack.length - 1];
    if (top && sameTarget(top.target, action.target)) {
      return state;
    }
    const visit = makeVisit(state.nextVisitSeq, action.target, catalog);
    return {
      activeStackSpace: state.activeStackSpace,
      spaceStacks: {
        ...state.spaceStacks,
        [state.activeStackSpace]: [...currentStack, visit],
      },
      nextVisitSeq: state.nextVisitSeq + 1,
    };
  }

  if (action.type === 'REPLACE_TARGET') {
    const currentStack = state.spaceStacks[state.activeStackSpace];
    if (currentStack.length === 0) {
      return state;
    }
    const visit = makeVisit(state.nextVisitSeq, action.target, catalog);
    return {
      activeStackSpace: state.activeStackSpace,
      spaceStacks: {
        ...state.spaceStacks,
        [state.activeStackSpace]: [...currentStack.slice(0, -1), visit],
      },
      nextVisitSeq: state.nextVisitSeq + 1,
    };
  }

  if (action.type === 'GO_BACK') {
    const currentStack = state.spaceStacks[state.activeStackSpace];
    if (currentStack.length <= 1) {
      return state;
    }
    return {
      activeStackSpace: state.activeStackSpace,
      spaceStacks: {
        ...state.spaceStacks,
        [state.activeStackSpace]: currentStack.slice(0, -1),
      },
      nextVisitSeq: state.nextVisitSeq,
    };
  }

  return state;
}

export interface NavStore {
  nav: NavState;
  selectSpace: (spaceId: SpaceId) => void;
  pushTarget: (target: NavTarget) => void;
  replaceTarget: (target: NavTarget) => void;
  goBack: () => void;
}

export function createNavStore(catalog: AppCatalog, initialSpace: SpaceId = 'mindspace') {
  return create<NavStore>((set) => ({
    nav: createInitialNavState(catalog, initialSpace),
    selectSpace: (spaceId) =>
      set((s) => ({ nav: transitionNav(s.nav, { type: 'SELECT_SPACE', spaceId }, catalog) })),
    pushTarget: (target) =>
      set((s) => ({ nav: transitionNav(s.nav, { type: 'PUSH_TARGET', target }, catalog) })),
    replaceTarget: (target) =>
      set((s) => ({ nav: transitionNav(s.nav, { type: 'REPLACE_TARGET', target }, catalog) })),
    goBack: () => set((s) => ({ nav: transitionNav(s.nav, { type: 'GO_BACK' }, catalog) })),
  }));
}
