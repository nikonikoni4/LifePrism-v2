import SwiftUI

/// Custom V3 5-tab bottom navigation bar (`首页 | 浏览 | 聊天 | 回顾 | 设置`).
/// Center "聊天" pod handles short-tap (navigate to Chat) AND continuous long-press + upward drag
/// (trigger blue-gradient voice recording overlay without leaving Home).
struct CustomTabBar: View {
    @ObservedObject var store: AppStore
    @ObservedObject var voice: VoiceOverlayController

    private var palette: LifePrismPalette { store.palette }

    private var centerLongPressEnabled: Bool {
        store.isHomeRoot || store.isChatRoot
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            tabButton(.home)
            tabButton(.browse)
            centerChatPod
            tabButton(.review)
            tabButton(.settings)
        }
        .padding(.horizontal, 6)
        .padding(.top, 4)
        .padding(.bottom, 2)
        .background(
            palette.nav
                .ignoresSafeArea(edges: .bottom)
                .shadow(color: palette.line.opacity(0.65), radius: 0, x: 0, y: -1)
        )
    }

    private func tabButton(_ tab: AppTab) -> some View {
        let isSelected = store.selectedTab == tab
        return Button {
            store.selectTab(tab)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: isSelected ? tab.selectedSystemImage : tab.systemImage)
                    .font(.system(size: 19, weight: isSelected ? .semibold : .regular))
                    .frame(height: 22)
                Text(tab.title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
            }
            .foregroundColor(isSelected ? palette.brand : palette.mute)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var centerChatPod: some View {
        let isSelected = store.selectedTab == .chat
        return ZStack {
            VStack(spacing: 2) {
                ZStack {
                    Capsule(style: .continuous)
                        .fill(palette.brand)
                        .frame(width: 44, height: 31)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(isSelected ? palette.soft : Color.clear, lineWidth: 2.5)
                        )
                        .shadow(color: palette.brand.opacity(0.20), radius: 5, x: 0, y: 2)

                    Image(systemName: "bubble.left")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(palette.onBrand)
                }

                Text(AppTab.chat.title)
                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? palette.brand : palette.mute)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)

            ContinuousLongPressSurface(
                longPressEnabled: centerLongPressEnabled,
                minimumPressDuration: 0.22,
                cancelThresholdPoints: 64,
                onTap: {
                    store.selectTab(.chat)
                },
                onLongPressBegin: {
                    voice.beginHold(store: store)
                },
                onCancelZoneChanged: { inCancel in
                    voice.setCancelZone(inCancel)
                },
                onLongPressEnd: { cancelled in
                    voice.finishHold(cancelled: cancelled, store: store)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 46)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("聊天")
        .accessibilityHint(centerLongPressEnabled ? "长按录音" : "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { store.selectTab(.chat) }
    }
}
