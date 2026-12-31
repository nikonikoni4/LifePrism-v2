#if targetEnvironment(simulator)
import QuickLook
import SwiftUI

/// Prototype only. The isolated navigation-test app never loads paired devices or real storage.
struct TransferPreviewEntry: View {
    static let enabled = ProcessInfo.processInfo.arguments.contains("-LifePrismNavigationTest")
        && ProcessInfo.processInfo.environment["LP_TRANSFER_PREVIEW"] != nil
    let palette: LifePrismPalette
    @State private var isOpen = false
    @StateObject private var thread = TransferPreviewThread.example()

    var body: some View {
        Button { thread.refresh(); isOpen = true } label: {
            Image(systemName: "paperplane")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .foregroundStyle(palette.ink)
                .background(palette.card.opacity(0.88), in: Circle())
                .shadow(color: palette.cardShadow, radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("文件传输助手")
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { break }
                thread.refresh()
            }
        }
        .fullScreenCover(isPresented: $isOpen) {
            TransferPreview(thread: thread)
                .preferredColorScheme(thread.isNight ? .dark : .light)
        }
    }
}

private extension TransferSample {
    // Both files are generated examples copied only into the preview simulator bundle.
    var url: URL? { Bundle.main.url(forResource: rawValue, withExtension: nil) }
    var bytes: Data? { url.flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) } }
}

@MainActor
private final class TransferPreviewThread: ObservableObject {
    @Published private var session: PersonalTransferSession
    @Published var draft = ""
    @Published var attachment: TransferSample?
    @Published var issue: String?
    var messages: [PersonalTransferSession.Message] { session.messages }
    private let clock: () -> Date
    let isNight: Bool

    init(session: PersonalTransferSession, isNight: Bool, clock: @escaping () -> Date) {
        self.session = session
        self.isNight = isNight
        self.clock = clock
    }

    static func example() -> TransferPreviewThread {
        let scene = ProcessInfo.processInfo.environment["LP_TRANSFER_PREVIEW"]
        let peer = MemoryTransferPeer()
        var session = PersonalTransferSession(port: peer)
        let now = Date()
        let start = scene == "expired" ? now.addingTimeInterval(-TransferPacket.lifetime) : now
        if scene != "empty" {
            session.receive(TransferPacket(id: UUID(), createdAt: start, content: .text("周六 07:30　东门集合")), at: start)
            if let data = TransferSample.document.bytes {
                session.receive(TransferPacket(id: UUID(), createdAt: start, content: .attachment(.document, data)), at: start)
            }
            if let data = TransferSample.photo.bytes { session.send(.attachment(.photo, data), at: start) }
            switch scene {
            case "failure": peer.route = .loseNextReceipt
            case "offline": peer.route = .offline
            case "relay": peer.route = .relay
            default: break
            }
            session.send(.text("沿湖步道，往返 8 公里"), at: start)
            session.refresh(at: now)
        }
        return TransferPreviewThread(session: session, isNight: scene == "night", clock: Date.init)
    }

    var canSend: Bool {
        attachment != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func send() {
        guard draft.utf8.count <= TransferPacket.maxTextBytes else {
            issue = "文字超过 64 KB，请分段发送。"
            return
        }
        let now = clock()
        if let attachment {
            guard let data = attachment.bytes else { issue = "附件暂时无法打开"; return }
            guard data.count <= TransferPacket.maxBytes else { issue = "附件超过 8 MB，请选择较小的文件。"; return }
            session.send(.attachment(attachment, data), at: now)
            self.attachment = nil
        }
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { session.send(.text(draft), at: now) }
        draft = ""
    }

    func refresh() { session.refresh(at: clock()) }
    func deliver(_ id: UUID) { session.retry(id, at: clock()) }
}

private struct TransferPreview: View {
    @ObservedObject var thread: TransferPreviewThread
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool
    @State private var preview: URL?
    @State private var copied: UUID?

    private var colors: LifePrismPalette { .forPhase(thread.isNight ? .night : .day) }
    private var accent: Color { Color(lpHex: thread.isNight ? "#85D7BF" : "#18685B") }
    private var tint: Color { Color(lpHex: thread.isNight ? "#204D44" : "#CDEEDC") }
    private var background: Color { thread.isNight ? colors.base : Color(lpHex: "#F5F4F0") }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let failed = thread.messages.first(where: { $0.delivery == .failed }) {
                HStack {
                    Label("未能确认送达", systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("重试") { thread.deliver(failed.id) }
                        .frame(minWidth: 44, minHeight: 44)
                }
                .font(.subheadline).padding(.horizontal, 16)
                .foregroundStyle(colors.danger).background(colors.danger.opacity(0.08))
            }
            timeline
            composer
        }
        .background(background.ignoresSafeArea())
        .tint(accent)
        .foregroundStyle(colors.text)
        .quickLookPreview($preview)
        .alert(thread.issue ?? "", isPresented: Binding(
            get: { thread.issue != nil },
            set: { if !$0 { thread.issue = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        }
    }

    private var header: some View {
        ZStack(alignment: .leading) {
            VStack(spacing: 3) {
                Text("文件传输助手").font(.headline)
                Text("7 天后自动清理").font(.caption).foregroundStyle(colors.mute)
            }
            .frame(maxWidth: .infinity)
            Button { dismiss() } label: {
                Image(systemName: "chevron.down").font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).accessibilityLabel("关闭传输助手")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(colors.nav.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 19) {
                    if !thread.messages.isEmpty {
                        Text("今天 09:41").font(.caption).foregroundStyle(colors.mute)
                            .padding(.top, 3)
                    }
                    ForEach(thread.messages) { message in
                        row(message)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16).padding(.top, 18)
            }
            .onChange(of: thread.messages.count) { _ in
                withAnimation { proxy.scrollTo("end", anchor: .bottom) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                if typing { proxy.scrollTo("end", anchor: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(background.onTapGesture { typing = false })
            .overlay {
                if thread.messages.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "paperplane").font(.system(size: 34, weight: .light))
                            .foregroundStyle(accent)
                        Text("发送文字、照片或文件到电脑").font(.subheadline)
                            .foregroundStyle(colors.mute)
                    }
                }
            }
        }
    }

    private func row(_ message: PersonalTransferSession.Message) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if message.fromPhone { Spacer(minLength: 32) } else { avatar(phone: false) }
            VStack(alignment: message.fromPhone ? .trailing : .leading, spacing: 6) {
                switch message.packet.content {
                case .text(let text):
                    Text(text)
                        .font(.body).lineSpacing(3)
                        .padding(.horizontal, 14).padding(.vertical, 11)
                        .background(message.fromPhone ? tint : colors.card, in: bubble)
                        .contentShape(bubble)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                                copied = message.id
                            } label: { Label("复制", systemImage: "doc.on.doc") }
                        }
                        .task(id: copied) {
                            if copied == message.id {
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                if !Task.isCancelled { copied = nil }
                            }
                        }
                case .attachment(let file, let data):
                    Button { open(file, expected: data) } label: {
                        if file == .photo, let photo = UIImage(data: data) {
                            Image(uiImage: photo).resizable().scaledToFit()
                                .frame(maxWidth: 248).clipShape(bubble)
                        } else {
                            fileCard(file, byteCount: data.count)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("预览" + file.rawValue)
                }
                if copied == message.id {
                    caption("已复制")
                } else if message.fromPhone {
                    switch message.delivery {
                    case .failed: Text("发送失败").font(.caption).foregroundStyle(colors.danger)
                    case .waiting: caption("等待设备上线", symbol: "clock")
                    case .relayed: caption("已中转，等待接收", symbol: "cloud")
                    case .received:
                        if thread.messages.last?.id == message.id { caption("已送达") }
                    }
                }
            }
            if message.fromPhone { avatar(phone: true) } else { Spacer(minLength: 32) }
        }
    }

    private var bubble: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    private func caption(_ text: String, symbol: String = "checkmark") -> some View {
        Label(text, systemImage: symbol)
            .labelStyle(.titleAndIcon).font(.caption).foregroundStyle(colors.mute)
    }

    private func avatar(phone: Bool) -> some View {
        Image(systemName: phone ? "iphone" : "desktopcomputer")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 37, height: 37)
            .background(Color(lpHex: phone ? "#26786B" : "#748DA3"), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityLabel(phone ? "iPhone" : "电脑")
    }

    private func fileCard(_ file: TransferSample, byteCount: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.fill").resizable().scaledToFit()
                .foregroundStyle(Color(lpHex: "#D65F4A"))
                .frame(width: 36, height: 44)
                .overlay(alignment: .bottom) {
                    Text(file == .document ? "PDF" : "PNG").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white).padding(.bottom, 7)
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(file.rawValue).font(.body.weight(.medium)).lineLimit(2)
                Text("\((byteCount + 1023) / 1024) KB").font(.caption).foregroundStyle(colors.mute)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(colors.mute)
        }
        .padding(14).frame(maxWidth: 248)
        .background(colors.card, in: bubble)
    }

    private func open(_ attachment: TransferSample, expected: Data? = nil) {
        typing = false
        if let expected, expected != attachment.bytes { thread.issue = "附件暂时无法打开"; return }
        preview = attachment.url
        if preview == nil { thread.issue = "附件暂时无法打开" }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if let attachment = thread.attachment {
                HStack {
                    Button { open(attachment) } label: {
                        Label(attachment.rawValue, systemImage: attachment == .photo ? "photo" : "doc")
                            .font(.subheadline).lineLimit(1)
                    }
                    Spacer()
                    Button { thread.attachment = nil } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("移除附件")
                }.padding(.leading, 12)
            }
            HStack(alignment: .bottom, spacing: 6) {
                Menu {
                    Button { thread.attachment = .photo } label: { Label("照片", systemImage: "photo") }
                    Button { thread.attachment = .document } label: { Label("文件", systemImage: "doc") }
                } label: {
                    Image(systemName: "plus.circle").font(.system(size: 26, weight: .regular))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("添加附件")
                TextField("输入消息", text: $thread.draft, axis: .vertical)
                    .focused($typing).lineLimit(1...5)
                    .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 44)
                    .background(background, in: RoundedRectangle(cornerRadius: 19))
                    .accessibilityIdentifier("transfer.draft")
                Button { thread.send() } label: {
                    Image(systemName: "arrow.up").font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(thread.isNight ? colors.base : Color.white)
                        .frame(width: 37, height: 37)
                        .background(thread.canSend ? accent : colors.mute.opacity(0.35), in: Circle())
                        .frame(width: 44, height: 44)
                }
                .disabled(!thread.canSend).accessibilityLabel("发送")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 9)
        .background(colors.nav.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider() }
    }
}
#endif
