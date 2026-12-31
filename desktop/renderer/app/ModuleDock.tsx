import React, { useCallback, useEffect, useRef, useState } from 'react';
import {
  Activity,
  Sprout,
  Compass,
  FileBarChart2,
  FilePenLine,
  LayoutGrid,
  Settings,
} from 'lucide-react';
import type { DockEntryDeclaration, SpaceId } from '@renderer/shared/navigation';
import { useDayPhase } from '@renderer/shared/ui/dayPhase';
import { ChatAvatar } from '@renderer/features/chat';

export interface ModuleDockProps {
  entries: readonly DockEntryDeclaration[];
  floating?: boolean;
  sideLauncher?: React.ReactNode;
  activeSpace: SpaceId | 'chat';
  onSelectSpace: (spaceId: SpaceId) => boolean;
  onOpenChat: () => void;
}

const ICON_BY_SPACE: Record<SpaceId, React.ComponentType<{ className?: string }>> = {
  home: LayoutGrid,
  habits: Sprout,
  report: FileBarChart2,
  mindspace: Compass,
  records: FilePenLine,
  activity: Activity,
  settings: Settings,
};

function dockItems(entries: ModuleDockProps['entries']) {
  const items: { spaceId: SpaceId | 'chat'; label: string; accentColor: string }[] = [...entries];
  const settings = items.findIndex((item) => item.spaceId === 'settings');
  items.splice(settings < 0 ? items.length : settings, 0, {
    spaceId: 'chat', label: '聊天', accentColor: '#386e87',
  });
  return items;
}

export function ModuleDock(props: ModuleDockProps) {
  const phase = useDayPhase();
  if (props.floating) return <FloatingDock {...props} />;
  const { entries, activeSpace, onSelectSpace, onOpenChat } = props;
  const dark = phase === 'night' && ['home', 'report', 'chat'].includes(activeSpace);
  return (
    <nav
      aria-label="主空间导航 Dock"
      data-testid="module-dock"
      className={`@container flex h-11 shrink-0 items-center justify-center gap-1 border-b px-1.5 ${
        dark ? 'bg-[#162333] border-white/10 text-slate-300' : 'bg-white border-slate-200 text-slate-600'
      }`}
    >
      {dockItems(entries).map(({ spaceId, label, accentColor }) => {
        const Icon = spaceId === 'chat' ? null : ICON_BY_SPACE[spaceId];
        const active = activeSpace === spaceId;
        return (
          <React.Fragment key={spaceId}>
            {spaceId === 'chat' && (
              <span role="separator" aria-orientation="vertical" data-testid="dock-separator-chat"
                className="mx-1 h-5 w-px bg-slate-400/40" />
            )}
            <button
              type="button"
              data-testid={`dock-item-${spaceId}`}
              aria-current={active ? 'page' : undefined}
              aria-label={spaceId === 'chat' ? '打开全屏聊天' : label}
              onClick={() => spaceId === 'chat' ? onOpenChat() : onSelectSpace(spaceId)}
              className={`flex h-8 items-center justify-center gap-1.5 rounded-lg px-1.5 @min-[570px]:px-2 text-[13px] @min-[820px]:px-3.5 whitespace-nowrap cursor-pointer focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-blue-500 ${
                active ? 'font-semibold' : dark ? 'hover:bg-white/10' : 'hover:bg-slate-100'
              }`}
              style={active ? {
                backgroundColor: dark ? '#31485f' : accentColor + '12',
                color: dark ? '#f8fafc' : accentColor,
              } : undefined}
            >
              <span className="hidden @min-[710px]:block">
                {Icon ? <Icon className="h-4 w-4" /> : <ChatAvatar size={20} />}
              </span>
              {label}
            </button>
            {spaceId === 'chat' && props.sideLauncher}
          </React.Fragment>
        );
      })}
    </nav>
  );
}

// Preserve the immersive layout and existing activation behavior in values and commitments.
const FloatingDock: React.FC<ModuleDockProps> = ({
  entries,
  activeSpace,
  onSelectSpace,
  onOpenChat,
}) => {
  const [visible, setVisible] = useState(false);
  const [hoveredSpace, setHoveredSpace] = useState<SpaceId | 'chat' | null>(null);
  const hideTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const dockRef = useRef<HTMLDivElement | null>(null);

  const cancelHide = useCallback(() => {
    if (hideTimerRef.current) {
      clearTimeout(hideTimerRef.current);
      hideTimerRef.current = null;
    }
  }, []);

  const showDock = useCallback(() => {
    cancelHide();
    setVisible(true);
  }, [cancelHide]);

  const scheduleHide = useCallback(() => {
    cancelHide();
    hideTimerRef.current = setTimeout(() => {
      if (dockRef.current?.contains(document.activeElement)) {
        return;
      }
      setVisible(false);
      setHoveredSpace(null);
    }, 160);
  }, [cancelHide]);

  useEffect(() => {
    return () => cancelHide();
  }, [cancelHide]);

  const items = dockItems(entries);
  const activeLabel = items.find((e) => e.spaceId === (hoveredSpace ?? activeSpace))?.label;

  return (
    <>
      {/* Top edge hover trigger strip inside client viewport */}
      <div
        aria-hidden="true"
        className="fixed top-0 left-0 right-0 h-3 z-40"
        onMouseEnter={showDock}
        onMouseLeave={scheduleHide}
      />

      {/* Keyboard-focusable subtle top handle when dock is hidden (a11y per 06-UI基础设施.md §2) */}
      <button
        type="button"
        onClick={showDock}
        onFocus={showDock}
        tabIndex={visible ? -1 : 0}
        aria-hidden={visible}
        aria-label="展开顶部导航 Dock"
        className={`fixed top-1.5 left-1/2 -translate-x-1/2 z-40 w-12 h-1.5 rounded-full bg-black/15 hover:bg-black/30 focus:bg-black/40 transition-opacity cursor-pointer ${
          visible ? 'opacity-0 pointer-events-none' : 'opacity-100'
        }`}
      />

      {/* Floating Frosted Glass Capsule Dock (matching original LifePrism/LifeWatch top Dock) */}
      <div
        ref={dockRef}
        data-testid="module-dock"
        onMouseEnter={showDock}
        onMouseLeave={scheduleHide}
        onBlur={(e) => {
          if (!dockRef.current?.contains(e.relatedTarget as Node | null)) {
            scheduleHide();
          }
        }}
        className={`fixed top-3.5 left-1/2 -translate-x-1/2 z-50 flex flex-col items-center transition-all duration-200 ${
          visible
            ? 'opacity-100 translate-y-0 pointer-events-auto'
            : 'opacity-0 -translate-y-4 pointer-events-none'
        }`}
      >
        <nav
          aria-label="主空间导航 Dock"
          className="px-3.5 py-2.5 rounded-[20px] bg-white/80 backdrop-blur-xl border border-white/70 shadow-[0_10px_32px_rgba(15,23,42,0.14),0_0_0_1px_rgba(15,23,42,0.06)]"
        >
          <div className="flex items-center gap-1.5">
            {items.map((entry) => {
              const Icon = entry.spaceId === 'chat' ? null : ICON_BY_SPACE[entry.spaceId];
              const isActive = entry.spaceId === activeSpace;
              const isHovered = entry.spaceId === hoveredSpace;

              return (
                <React.Fragment key={entry.spaceId}>
                  {entry.spaceId === 'chat' && (
                    <span
                      role="separator"
                      aria-orientation="vertical"
                      data-testid="dock-separator-chat"
                      className="w-px h-6 mx-0.5 bg-slate-400/40"
                    />
                  )}
                  <button
                    type="button"
                    data-testid={`dock-item-${entry.spaceId}`}
                    aria-label={entry.spaceId === 'chat' ? '打开全屏聊天' : entry.label}
                    aria-current={isActive ? 'page' : undefined}
                    onMouseEnter={() => setHoveredSpace(entry.spaceId)}
                    onMouseLeave={() =>
                      setHoveredSpace((prev) => (prev === entry.spaceId ? null : prev))
                    }
                    onFocus={() => {
                      showDock();
                      setHoveredSpace(entry.spaceId);
                    }}
                    onClick={() => {
                      if (entry.spaceId === 'chat') {
                        setVisible(false);
                        setHoveredSpace(null);
                        onOpenChat();
                        return;
                      }
                      onSelectSpace(entry.spaceId);
                      scheduleHide();
                    }}
                    className="relative flex flex-col items-center justify-center w-11 h-11 rounded-2xl transition-transform duration-150 cursor-pointer hover:scale-110 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[#2056A8]"
                    style={{
                      backgroundColor: isActive
                        ? 'rgba(255, 255, 255, 0.96)'
                        : isHovered
                          ? 'rgba(241, 245, 249, 0.9)'
                          : 'transparent',
                      color: isActive || isHovered ? entry.accentColor : '#64748B',
                      boxShadow: isActive ? '0 2px 8px rgba(15,23,42,0.08)' : undefined,
                    }}
                  >
                    {Icon ? <Icon className="w-5 h-5" /> : <ChatAvatar size={28} />}
                    {isActive && (
                      <span
                        aria-hidden="true"
                        className="absolute -bottom-1.5 w-1.5 h-1.5 rounded-full"
                        style={{ backgroundColor: entry.accentColor }}
                      />
                    )}
                  </button>
                </React.Fragment>
              );
            })}
          </div>
        </nav>

        {/* Active / Hovered Module Name Pill */}
        {activeLabel && (
          <div className="mt-2.5 pointer-events-none">
            <span className="px-3 py-1 rounded-full bg-slate-800/85 text-white text-xs font-medium shadow-md whitespace-nowrap">
              {activeLabel}
            </span>
          </div>
        )}
      </div>
    </>
  );
};
