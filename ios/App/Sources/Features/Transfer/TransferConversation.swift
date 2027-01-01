import LifePrismBootstrap
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct TransferConversation: View {
    let palette: LifePrismPalette
    let service: FileTransferService?
    @State private var rows: [TransferRecord] = []
    @State private var thread: String?
    @State private var ready = false
    @State private var draft = ""
    @State private var notice: String?
    @State private var issue: String?
    @State private var preview: URL?
    @State private var photo: PhotosPickerItem?
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var sending = false
    @FocusState private var typing: Bool
    @Environment(\.scenePhase) private var phase
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var enabled = false

    private var accent: Color { Color(lpHex: palette.colorScheme == .dark ? "#85D7BF" : "#18685B") }
    private var background: Color { palette.colorScheme == .dark ? palette.base : Color(lpHex: "#F5F4F0") }
    private var bubbleColor: Color { Color(lpHex: palette.colorScheme == .dark ? "#204D44" : "#CDEEDC") }
    private var canSend: Bool { ready && !sending && enabled }
    private var canSendText: Bool { canSend && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            TransferHeader(palette: palette, synchronize: ready && enabled ? syncNow : nil)
            if let notice {
                Text(notice).font(.subheadline).foregroundStyle(palette.mute)
                    .multilineTextAlignment(.center).padding(12)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    let lastSent = rows.last(where: { $0.mine })?.id
                    LazyVStack(spacing: 15) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                            if index == 0 || item.created - rows[index - 1].created > 300 {
                                let date = Date(timeIntervalSince1970: TimeInterval(item.created))
                                Text(date, format: Calendar.current.isDateInToday(date)
                                     ? .dateTime.hour().minute()
                                     : .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                                    .font(.caption).foregroundStyle(palette.mute)
                            }
                            row(item, latest: item.id == lastSent)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: rows.last?.id) { _ in proxy.scrollTo("end", anchor: .bottom) }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    if typing { proxy.scrollTo("end", anchor: .bottom) }
                }
                .background(background.onTapGesture { typing = false })
                .overlay {
                    if rows.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "paperplane").font(.system(size: 34, weight: .light)).foregroundStyle(accent)
                            if ready { Text("发送文字、照片或文件到电脑").font(.subheadline).foregroundStyle(palette.mute) }
                        }
                    }
                }
            }
            composer
        }
        .foregroundStyle(palette.text)
        .background(background.ignoresSafeArea())
        .preferredColorScheme(palette.colorScheme)
        .tint(accent)
        .task(id: enabled && phase == .active) {
            guard enabled, phase == .active else { return }
            while !Task.isCancelled {
                await reload()
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { break }
            }
        }
        .quickLookPreview($preview)
        .photosPicker(isPresented: $showPhotos, selection: $photo, matching: .images)
        .onChange(of: photo) { choice in
            guard let choice else { return }
            Task {
                defer { photo = nil }
                do {
                    guard let data = try await choice.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadCorruptFile) }
                    if TransferRecord.isImage(data) {
                        let ext = data.starts(with: [137, 80]) ? "png" : data.starts(with: [71, 73]) ? "gif" :
                            data.starts(with: [82, 73]) ? "webp" : "jpg"
                        await send(.image, "照片." + ext, data)
                    } else if let jpg = UIImage(data: data)?.jpegData(compressionQuality: 0.9) {
                        await send(.image, "照片.jpg", jpg)
                    } else { issue = "照片无法读取，请改用文件发送。" }
                } catch { issue = "未能读取照片，请重试。" }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item]) { result in
            guard case .success(let url) = result else { return }
            Task {
                do {
                    let data = try await Task.detached {
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        let handle = try FileHandle(forReadingFrom: url)
                        defer { try? handle.close() }
                        var data = Data()
                        while data.count <= 8*1024*1024, let part = try handle.read(upToCount: 256*1024), !part.isEmpty {
                            data.append(part)
                        }
                        return data
                    }.value
                    await send(TransferRecord.isImage(data) ? .image : .file, url.lastPathComponent, data)
                } catch { issue = "未能读取文件，请检查文件是否已下载。" }
            }
        }
        .alert("文件传输", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(issue ?? "") }
    }

    private func syncNow() async -> Bool {
        guard enabled, phase == .active, let thread, let service else { return false }
        let success = await service.refresh(thread: thread)
        guard !Task.isCancelled else { return false }
        await reload()
        return success && ready && notice == nil
    }

    private func reload() async {
        guard let service else { notice = "请先配对电脑或连接同一个云端。"; return }
        do {
            let next = try await service.list(thread: thread)
            thread = next.thread
            if next.items != rows { rows = next.items }
            notice = await service.notice
            ready = true
        } catch {
            ready = false
            rows = []
            preview = nil
            notice = error.localizedDescription
        }
    }

    private func send(_ kind: TransferRecord.Kind, _ name: String, _ bytes: Data) async {
        guard canSend, let thread, let service else { return }
        sending = true
        defer { sending = false }
        do {
            try await service.enqueue(thread: thread, kind: kind, name: name, data: bytes)
            if kind == .text { draft = "" }
            await reload()
        } catch { issue = error.localizedDescription }
    }

    private func row(_ item: TransferRecord, latest: Bool) -> some View {
        HStack(alignment: .top, spacing: 9) {
            if item.mine { Spacer(minLength: 30) } else { avatar(false) }
            VStack(alignment: item.mine ? .trailing : .leading, spacing: 5) {
                if let text = item.text {
                    Text(text).textSelection(.enabled).padding(.horizontal, 14).padding(.vertical, 11)
                        .background(item.mine ? bubbleColor : palette.card, in: RoundedRectangle(cornerRadius: 14))
                        .contextMenu {
                            Button {
                                UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                            } label: { Label("复制", systemImage: "doc.on.doc") }
                        }
                } else if let service {
                    TransferAttachment(item: item, service: service, palette: palette, preview: $preview)
                }
                if item.mine {
                    HStack(spacing: 6) {
                        switch item.status {
                        case .pending: Text("待发送")
                        case .sent: Text("已中转，等待接收")
                        case .delivered:
                            if latest { Label("已送达", systemImage: "checkmark") }
                        case .failed:
                            Text("发送失败").foregroundStyle(palette.danger)
                            Button("重试") {
                                Task {
                                    do { try await service?.retry(item); await reload() }
                                    catch { issue = error.localizedDescription }
                                }
                            }.padding(.vertical, 8)
                        }
                    }.font(.caption).foregroundStyle(palette.mute)
                }
            }
            if item.mine { avatar(true) } else { Spacer(minLength: 30) }
        }
    }

    private func avatar(_ mine: Bool) -> some View {
        Image(systemName: mine ? "iphone" : "desktopcomputer")
            .foregroundStyle(.white).frame(width: 37, height: 37)
            .background(Color(lpHex: mine ? "#26786B" : "#748DA3"), in: RoundedRectangle(cornerRadius: 11))
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Menu {
                Button { showPhotos = true } label: { Label("照片", systemImage: "photo") }
                Button { showFiles = true } label: { Label("文件", systemImage: "doc") }
            } label: {
                Image(systemName: "plus.circle").font(.system(size: 26)).frame(width: 44, height: 44)
            }.accessibilityLabel("添加附件").disabled(!canSend)
            TextField("输入消息", text: $draft, axis: .vertical)
                .focused($typing).lineLimit(1...5)
                .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 44)
                .background(background, in: RoundedRectangle(cornerRadius: 19))
                .accessibilityIdentifier("transfer.draft").disabled(!canSend)
            Button {
                Task { await send(.text, "", Data(draft.utf8)) }
            } label: {
                Image(systemName: "arrow.up").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(palette.colorScheme == .dark ? palette.base : .white)
                    .frame(width: 37, height: 37).background(canSendText ? accent : palette.mute.opacity(0.35), in: Circle())
                    .frame(width: 44, height: 44)
            }.disabled(!canSendText).accessibilityLabel("发送")
        }
        .padding(.horizontal, 8).padding(.vertical, 9)
        .background(palette.nav.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Divider() }
    }
}

private struct TransferAttachment: View {
    let item: TransferRecord
    let service: FileTransferService
    let palette: LifePrismPalette
    @Binding var preview: URL?
    @State private var url: URL?
    @State private var thumbnail: UIImage?
    @State private var failed = false

    var body: some View {
        Button { preview = url } label: {
            if let thumbnail {
                TransferPhoto(image: thumbnail)
            } else {
                TransferFileCard(name: item.name, size: item.size, palette: palette, failed: failed)
            }
        }
        .buttonStyle(.plain)
        .disabled(url == nil)
        .accessibilityLabel(failed ? "附件无法读取" + item.name : "预览" + item.name)
        .task(id: item.id) {
            do {
                let file = try await service.attachment(item)
                url = file
                if item.kind == .image {
                    thumbnail = await UIImage(contentsOfFile: file.path)?.byPreparingThumbnail(ofSize: CGSize(width: 540, height: 540))
                }
            } catch { failed = true }
        }
    }
}

struct TransferPhoto: View {
    let image: UIImage

    var body: some View {
        let scale = min(222 / max(image.size.width, 1), 184 / max(image.size.height, 1))
        Image(uiImage: image).resizable().scaledToFit()
            .frame(idealWidth: image.size.width * scale, maxWidth: image.size.width * scale,
                   maxHeight: image.size.height * scale)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct TransferFileCard: View {
    let name: String
    let size: Int
    let palette: LifePrismPalette
    var failed = false

    var body: some View {
        let ext = (name as NSString).pathExtension.uppercased()
        HStack(spacing: 10) {
            Image(systemName: "doc.fill").resizable().scaledToFit()
                .foregroundStyle(Color(lpHex: "#D65F4A"))
                .frame(width: 36, height: 44)
                .overlay(alignment: .bottom) {
                    if !ext.isEmpty && ext.count <= 4 {
                        Text(ext).font(.system(size: 10, weight: .bold)).lineLimit(1)
                            .foregroundStyle(.white).padding(.bottom, 7)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(failed ? "附件无法读取" : size < 1024 ? "\(size) B" : "\((size + 1023) / 1024) KB")
                    .font(.caption).foregroundStyle(failed ? palette.danger : palette.mute)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.mute)
        }
        .padding(12).frame(maxWidth: 222)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
