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
    private struct Presentation: Identifiable {
        let id = UUID()
        #if targetEnvironment(simulator)
        let thread: TransferPreviewThread?
        #endif
    }

    let palette: LifePrismPalette
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var enabled = false
    @State private var presentation: Presentation?
    #if targetEnvironment(simulator)
    // The owner survives toggling visibility. The test peer is created only when explicitly opened.
    @State private var testThread: TransferPreviewThread?
    #endif

    var body: some View {
        if enabled {
            Button(action: open) {
                Image(systemName: "paperplane")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(palette.ink)
                    .background(palette.card.opacity(0.88), in: Circle())
                    .shadow(color: palette.cardShadow, radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("文件传输助手")
            .fullScreenCover(item: $presentation) { selection in
                #if targetEnvironment(simulator)
                if let thread = selection.thread {
                    TransferPreview(thread: thread)
                        .preferredColorScheme(thread.isNight ? .dark : .light)
                } else {
                    unavailable
                }
                #else
                unavailable
                #endif
            }
        }
    }

    private func open() {
        guard enabled else { return }
        #if targetEnvironment(simulator)
        let thread = testThread ?? TransferPreviewThread.isolatedExample()
        testThread = thread
        presentation = Presentation(thread: thread)
        #else
        presentation = Presentation()
        #endif
    }

    // The preference enables the entry point. It never grants a network capability.
    private var unavailable: some View {
        VStack(spacing: 0) {
            TransferHeader(palette: palette)
            VStack(spacing: 10) {
                Image(systemName: "paperplane")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(palette.brand)
                Text("文件传输尚未接通").font(.headline)
                Text("当前版本暂时无法收发消息和文件。")
                    .font(.subheadline).foregroundStyle(palette.mute)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 6) {
                Button {} label: {
                    Image(systemName: "plus.circle").font(.system(size: 26))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("添加附件")
                TextField("输入消息", text: .constant(""))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(palette.base, in: RoundedRectangle(cornerRadius: 19))
                    .accessibilityIdentifier("transfer.draft")
                Button {} label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 36))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("发送")
            }
            .disabled(true)
            .foregroundStyle(palette.mute.opacity(0.42))
            .padding(.horizontal, 8).padding(.vertical, 9)
            .background(palette.nav.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Divider() }
        }
        .foregroundStyle(palette.text)
        .background(palette.base.ignoresSafeArea())
        .preferredColorScheme(palette.colorScheme)
    }
}

struct TransferHeader: View {
    let palette: LifePrismPalette
    var subtitle: String? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 3) {
                Text("文件传输助手").font(.headline)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(palette.mute)
                }
            }
            .padding(.horizontal, 44)
            .frame(maxWidth: .infinity)
            Button { dismiss() } label: {
                Image(systemName: "chevron.down").font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).accessibilityLabel("关闭传输助手")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(palette.nav.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Divider() }
    }
}
