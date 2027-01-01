import SwiftUI
import UIKit
import SyncContext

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
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var transferEnabled = false
    @State private var isKeyboardVisible = false
    @State private var showingInvitation = false
    @State private var showingStorageAlert = false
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
        .task(id: transferEnabled && scenePhase == .active) {
            guard transferEnabled, scenePhase == .active, let service = store.fileTransfers else { return }
            while !Task.isCancelled {
                await service.refresh()
                do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { break }
            }
        }
        .onAppear {
            showingInvitation = store.storageInvitation != nil
            showingStorageAlert = store.storageAlert != nil
        }
        .onChange(of: store.storageInvitation) { showingInvitation = $0 != nil }
        .onChange(of: store.storageAlert) { showingStorageAlert = $0 != nil }
        .alert("接入云端同步？", isPresented: $showingInvitation, presenting: store.storageInvitation) { offer in
            Button("接受并连接") { respond(to: offer, accept: true) }
            Button("拒绝", role: .cancel) { respond(to: offer, accept: false) }
        } message: { offer in
            let change = store.storageReady ? "接入后将切换当前云端连接，保留本机记录。" : ""
            Text("已配对的「\(store.pairedHostDisplayName)」邀请你加入「\(offer.bucket)」。这台 iPhone 将能读取历史记录并上传更改。\(change)")
        }
        .alert("云端授权未完成", isPresented: $showingStorageAlert) {
            Button("查看同步设置") {
                Task { @MainActor in
                    store.storageAlert = nil
                    store.openSyncSettings()
                }
            }
            Button("关闭", role: .cancel) { Task { @MainActor in store.storageAlert = nil } }
        } message: {
            Text(store.storageAlert ?? "")
        }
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

    private func respond(to offer: S3ConfigOffer, accept: Bool) {
        // Dismissal changes only local presentation state. Recheck the offer after the update.
        Task { @MainActor in
            guard store.storageInvitation == offer else { return }
            store.answerInvitation(offer, accept: accept)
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

                if !isKeyboardVisible && store.selectedTab != .chat &&
                    !(store.selectedTab == .home && store.homePath.last == .personalTransfer) {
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
                .toolbar(tab == .settings ? .visible : .hidden, for: .navigationBar)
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
        case .personalTransfer:
            TransferDestination(store: store)
                .customBackNavigation()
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
