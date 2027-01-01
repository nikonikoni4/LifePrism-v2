import SwiftUI

enum TransferPreference {
    static let enabledKey = "lifeprism.transfer.enabled"
    // Each UI test keeps its own domain across relaunches without affecting other cases.
    static let store: UserDefaults? = {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-LifePrismNavigationTest"),
           let value = ProcessInfo.processInfo.environment["LP_TRANSFER_TEST_RUN"],
           let id = UUID(uuidString: value) {
            return UserDefaults(suiteName: "lifeprism.transfer.tests." + id.uuidString)
        }
        #endif
        return nil
    }()
}

struct TransferEntry: View {
    let palette: LifePrismPalette
    let store: AppStore
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var enabled = false

    var body: some View {
        if enabled {
            Button { store.push(.personalTransfer, in: .home) } label: {
                Image(systemName: "paperplane")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(palette.ink)
                    .background(palette.card.opacity(0.88), in: Circle())
                    .shadow(color: palette.cardShadow, radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文件传输助手")
        }
    }
}

struct TransferDestination: View {
    @ObservedObject var store: AppStore

    var body: some View {
        #if targetEnvironment(simulator)
        if let thread = store.transferPreview {
            TransferPreview(thread: thread)
        } else {
            TransferConversation(palette: store.palette, service: store.fileTransfers)
        }
        #else
        TransferConversation(palette: store.palette, service: store.fileTransfers)
        #endif
    }
}

struct TransferHeader: View {
    let palette: LifePrismPalette
    let synchronize: (() async -> Bool)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var syncing = false
    @State private var synced = false
    @State private var request = 0

    var body: some View {
        ZStack {
            VStack(spacing: 2) {
                Text("文件传输助手").font(.headline)
                Text(syncing ? "正在同步…" : synced ? "已同步" : "7 天后自动清理")
                    .font(.caption).foregroundStyle(palette.mute)
            }
            .padding(.horizontal, 52)
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 19, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭传输助手")
                Spacer()
                Button {
                    syncing = true
                    synced = false
                    request += 1
                } label: {
                    Group {
                        if syncing { ProgressView() }
                        else { Image(systemName: synced ? "checkmark" : "arrow.triangle.2.circlepath") }
                    }
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                }
                .accessibilityLabel("立即同步")
                .disabled(syncing || synchronize == nil)
                .opacity(synchronize == nil ? 0.4 : 1)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(palette.nav.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Divider() }
        .task(id: request) {
            guard syncing else { return }
            guard let synchronize else { syncing = false; return }
            let success = await synchronize()
            guard !Task.isCancelled else { return }
            syncing = false
            synced = success
            if success {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled { synced = false }
            }
        }
        .onDisappear {
            syncing = false
            synced = false
        }
        .onChange(of: phase) { newPhase in
            if newPhase != .active {
                synced = false
                syncing = false
                request += 1
            }
        }
    }
}
