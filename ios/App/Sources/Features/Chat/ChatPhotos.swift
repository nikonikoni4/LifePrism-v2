import ChatContext
import PhotosUI
import SwiftUI

struct ChatPhotoButton: View {
    @ObservedObject var store: AppStore
    @ObservedObject var composer: ChatComposer
    let session: String
    @State private var library = false
    @State private var camera = false
    @State private var selection: [PhotosPickerItem] = []
    private var available: Int { ChatImages.limit - (composer.photos[session]?.count ?? 0) }

    var body: some View {
        Menu {
            Button { library = true } label: { Label("相册", systemImage: "photo.on.rectangle") }
            Button { camera = true } label: { Label("拍照", systemImage: "camera") }
        } label: {
            Group {
                if composer.preparing { ProgressView() }
                else { Image(systemName: "plus.circle").font(.system(size: 23)) }
            }.frame(width: 44, height: 44)
        }
        .accessibilityLabel(composer.preparing ? "正在处理照片" : "添加图片")
        .disabled(composer.running || composer.preparing || available < 1)
        .photosPicker(isPresented: $library, selection: $selection,
                      maxSelectionCount: max(1, available), selectionBehavior: .ordered, matching: .images)
        .onChange(of: selection) { items in
            guard !items.isEmpty else { return }
            selection = []
            Task { await composer.add(items.map(JournalPhotoSource.library), session: session, store: store) }
        }
        .sheet(isPresented: $camera) {
            CameraImagePickerSheet(onCapture: { image in
                camera = false
                Task { await composer.add([.camera(image)], session: session, store: store) }
            }, onCancel: { camera = false })
        }
    }
}

private struct ChatPhotoPreview: Identifiable {
    let id: String
    let items: [PhotoLightboxItem]
}

struct ChatPhotoStrip: View {
    @ObservedObject var store: AppStore
    let session: String
    let ids: [String]
    let draft: [ChatComposer.Photo]
    var remove: ((String) -> Void)?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var preview: ChatPhotoPreview?
    @State private var reload = 0
    @State private var loading = false
    private var keys: [String] { draft.isEmpty ? ids : draft.map(\.id) }

    var body: some View {
        HStack(spacing: 5) {
            ForEach(keys, id: \.self) { key in
                Button {
                    Task { await open(key) }
                } label: {
                    Group {
                        if let image = draft.first(where: { $0.id == key })?.thumbnail ?? thumbnails[key] {
                            Image(uiImage: image).resizable().scaledToFill()
                        } else if loading { ProgressView() }
                        else { Text("待同步").font(.caption2).foregroundColor(store.palette.mute) }
                    }
                    .frame(width: 49, height: 49)
                    .background(store.palette.soft)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .accessibilityLabel("预览图片")
                .overlay(alignment: .topTrailing) {
                    if let remove {
                        Button { remove(key) } label: {
                            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.64)).font(.system(size: 19))
                                .frame(width: 32, height: 32).contentShape(Rectangle())
                        }.offset(x: 8, y: -8).accessibilityLabel("移除图片")
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .task(id: "\(session)/\(ids.joined())/\(store.dataVersion)/\(reload)") {
            guard !ids.isEmpty else { return }
            loading = true
            let owner = session
            for key in ids where thumbnails[key] == nil {
                let image: UIImage? = try? await store.runOnStorage { node -> UIImage? in
                    guard let bytes = try node.chat.image(id: key, session: owner) else { return nil }
                    return UIImage(data: bytes)?.preparingThumbnail(of: CGSize(width: 200, height: 200))
                }
                guard !Task.isCancelled else { return }
                thumbnails[key] = image
            }
            loading = false
        }
        .fullScreenCover(item: $preview) { item in
            PhotoLightboxSheet(items: item.items, initialIndex: item.items.firstIndex { $0.id == item.id } ?? 0,
                               onRemove: remove, onClose: { preview = nil })
        }
    }

    @MainActor private func open(_ key: String) async {
        let owner = session
        var items: [PhotoLightboxItem] = []
        if draft.isEmpty {
            let selection = ids
            items = (try? await store.runOnStorage { node in
                selection.compactMap { id -> PhotoLightboxItem? in
                    guard let bytes = try? node.chat.image(id: id, session: owner),
                          let image = UIImage(data: bytes) else { return nil }
                    return PhotoLightboxItem(id: id, image: image)
                }
            }) ?? []
        } else {
            items = draft.map { PhotoLightboxItem(id: $0.id, image: UIImage(data: $0.bytes) ?? $0.thumbnail) }
        }
        guard store.activeChatSessionID == owner else { return }
        if items.contains(where: { $0.id == key }) { preview = ChatPhotoPreview(id: key, items: items) }
        else { reload += 1; store.showToast("图片尚未同步完成，请稍后重试") }
    }
}
