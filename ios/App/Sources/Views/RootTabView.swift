import SwiftUI
import UIKit

// Only the visible navigation stack may override the status bar and alert appearance.
struct PageColorScheme: PreferenceKey {
    static let defaultValue: ColorScheme? = nil
    static func reduce(value: inout ColorScheme?, nextValue: () -> ColorScheme?) {
        if let next = nextValue() { value = next }
    }
}

/// Reserve the bottom of the active page for persistent controls.
struct TopToastPlacement: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct RootTabView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var voice: VoiceOverlayController
    @Environment(\.scenePhase) private var scenePhase
    @State private var isKeyboardVisible = false
    @State private var pageScheme: ColorScheme?
    @State private var prefersTopToast = false

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        Group {
            if let fatal = store.startupError {
                startupErrorView(fatal)
            } else {
                mainShell
            }
        }
        .onPreferenceChange(PageColorScheme.self) { pageScheme = $0 }
        .onPreferenceChange(TopToastPlacement.self) { prefersTopToast = $0 }
        .preferredColorScheme(pageScheme ?? palette.colorScheme)
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                store.handleAppBecameActive()
            } else {
                store.handleAppDidLeaveActive()
                voice.abort(store: store)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            // Chat hides CustomTabBar unconditionally, so avoid triggering full RootTabView rebuilds during chat keyboard animations.
            if store.selectedTab != .chat && !isKeyboardVisible {
                isKeyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if isKeyboardVisible {
                isKeyboardVisible = false
            }
        }
    }

    private func startupErrorView(_ fatal: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundColor(.red)
            Text("LifePrism 启动失败")
                .font(.headline)
            Text(fatal)
                .font(.caption.monospaced())
                .multilineTextAlignment(.center)
                .padding()
        }
        .padding()
    }

    private var mainShell: some View {
        ZStack(alignment: .bottom) {
            // Stack content strictly ABOVE CustomTabBar so Form/List/ScrollView never get occluded.
            // Hide CustomTabBar while the keyboard is open so typing views maximize space cleanly.
            VStack(spacing: 0) {
                ZStack {
                    tabStack(tab: .home, path: $store.homePath) {
                        HomeView(store: store)
                    }
                    tabStack(tab: .browse, path: $store.browsePath) {
                        BrowseView(store: store)
                    }
                    tabStack(tab: .chat, path: $store.chatPath) {
                        ChatView(store: store, voice: voice, composer: store.composer)
                    }
                    tabStack(tab: .review, path: $store.reviewPath) {
                        ReviewPlaceholderView(store: store)
                    }
                    tabStack(tab: .settings, path: $store.settingsPath) {
                        SettingsView(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !isKeyboardVisible && store.selectedTab != .chat {
                    CustomTabBar(store: store, voice: voice)
                }
            }
            .background(palette.base.ignoresSafeArea())

            if let toast = store.toastMessage, !toast.isEmpty {
                let atTop = store.isChatRoot || prefersTopToast
                toastBanner(toast)
                    .padding(.bottom, atTop ? 0 : isKeyboardVisible ? 16 : 64)
                    .padding(.top, atTop ? 64 : 0)
                    .frame(maxHeight: .infinity, alignment: atTop ? .top : .bottom)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(9)
            }

            if voice.isVisible {
                VoiceRecordingOverlay(
                    isReady: voice.isReady,
                    isCancelling: voice.isCancelling,
                    sessionTitle: voice.sessionTitle,
                    transcript: voice.transcript,
                    released: voice.released,
                    sendOnRelease: voice.sendOnRelease,
                    waveformLevels: voice.waveformLevels
                )
                .zIndex(10)
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.toastMessage)
        .animation(.easeOut(duration: 0.15), value: voice.isVisible)
    }

    private func tabStack<Root: View>(
        tab: AppTab,
        path: Binding<[AppDestination]>,
        @ViewBuilder root: () -> Root
    ) -> some View {
        let isActive = store.selectedTab == tab
        return NavigationStack(path: path) {
            root()
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: AppDestination.self) { dest in
                    destinationView(for: dest)
                }
        }
        .transformPreference(PageColorScheme.self) { if !isActive { $0 = nil } }
        .transformPreference(TopToastPlacement.self) { if !isActive { $0 = false } }
        .opacity(isActive ? 1 : 0)
        .allowsHitTesting(isActive)
        .accessibilityHidden(!isActive)
    }

    @ViewBuilder
    private func destinationView(for destination: AppDestination) -> some View {
        switch destination {
        case .diary(let date, let startInEdit):
            DiaryView(store: store, initialDate: date, startInEdit: startInEdit)
        case .mood(let mode, let initialDay, let entryID):
            MoodView(store: store, initialMode: mode, initialDay: initialDay, initialEntryID: entryID)
        case .chatRecord(let target):
            ChatRecordDetailView(store: store, target: target)
        case .valuesPlaceholder:
            ValuesPlaceholderView(store: store)
        case .commitmentsPlaceholder:
            CommitmentsPlaceholderView(store: store)
        case .habits:
            HabitsView(store: store)
        case .records(let external, let day, let typeId, let query, let createOnOpen):
            RecordsView(
                store: store, external: external, day: day,
                initialTypeId: typeId, initialQuery: query, createOnOpen: createOnOpen
            )
        case .timeTimeline(let date):
            TimeTimelineView(store: store, initialDate: date)
        case .timeOverview(let date):
            TimeOverviewView(store: store, initialDate: date)
        case .chatSessionsPlaceholder:
            ChatSessionsView(store: store)
        case .settingsSync:
            SyncAndPairingView(store: store)
        case .settingsLlm:
            LlmSettingsView(store: store)
        case .settingsStorage:
            StorageSettingsView(store: store)
        case .settingsVoice:
            VoiceSettingsView()
        case .settingsAppearance:
            AppearanceSettingsView(store: store)
        case .settingsDiagnostics:
            DiagnosticsView(store: store)
        }
    }

    private func toastBanner(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(lpHex: "#142739").opacity(0.93))
                    .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 4)
            )
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
    }
}
