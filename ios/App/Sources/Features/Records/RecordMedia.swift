import AVKit
import CoreTransferable
import LifePrismAdapters
import LifePrismShared
import MediaContext
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Owns only temporary copies made for a draft or playback. Never owns blob URLs.
final class RecordTempFile: Sendable {
    let url: URL

    init(ext: String) {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("record-\(UUID().uuidString)").appendingPathExtension(ext)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    static func copy(_ source: URL, ext: String) throws -> RecordTempFile {
        let file = RecordTempFile(ext: ext)
        do { try FileManager.default.linkItem(at: source, to: file.url) }
        catch { try FileManager.default.copyItem(at: source, to: file.url) }
        return file
    }
}

struct RecordMovie: Transferable {
    let file: RecordTempFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.lowercased()
            return RecordMovie(file: try RecordTempFile.copy(received.file, ext: ext.isEmpty ? "mov" : ext))
        }
    }
}

struct RecordAttachment: Identifiable {
    let id: String
    let saved: MediaAttachment?
    let temp: RecordTempFile?
    let kind: MediaKind
    let ext: String
    let mime: String
    let preview: UIImage?

    init(_ item: MediaAttachment) {
        id = item.id
        preview = nil
        saved = item
        temp = nil
        kind = item.mediaKind
        ext = item.ext
        mime = item.mimeType
    }

    init(_ file: RecordTempFile, kind: MediaKind, preview: UIImage? = nil) {
        self.preview = preview
        id = UUID().uuidString
        saved = nil
        temp = file
        self.kind = kind
        ext = file.url.pathExtension.lowercased()
        mime = UTType(filenameExtension: ext)?.preferredMIMEType?.lowercased() ?? "application/octet-stream"
    }

    var edit: AttachmentEdit {
        if let temp { return .add(temp.url, kind, ext, mime) }
        return .keep(id)
    }

    static func photo(_ source: JournalPhotoSource) async throws -> RecordAttachment {
        let file = RecordTempFile(ext: "jpg")
        let (jpeg, preview) = try await source.prepare(maxPixelSize: 1000)
        try jpeg.write(to: file.url, options: .atomic)
        return RecordAttachment(file, kind: .image, preview: preview)
    }
}

struct RecordMediaView: View {
    @ObservedObject var store: AppStore
    let file: RecordAttachment
    @State private var url: URL?
    @State private var image: UIImage?
    @State private var unavailable = false
    @State private var preview = false

    init(store: AppStore, attachment: MediaAttachment) {
        self.store = store
        file = RecordAttachment(attachment)
    }

    init(store: AppStore, file: RecordAttachment) {
        self.store = store
        self.file = file
    }

    private var label: String {
        switch file.kind {
        case .image: return "照片"
        case .video: return "视频"
        case .audio: return "录音"
        case .file: return "文件"
        }
    }

    var body: some View {
        Button { preview = true } label: {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("查看照片")
            } else {
                HStack {
                    Image(systemName: icon)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(unavailable ? "\(label)暂不可用，请同步后重试" : "\(label) · \(file.ext.uppercased())")
                            .font(.subheadline)
                        if let text = file.saved?.transcriptText, !text.isEmpty {
                            Text(text).font(.caption).foregroundColor(.secondary).lineLimit(4)
                        }
                    }
                    Spacer()
                    if !unavailable && url == nil { ProgressView() }
                    else if !unavailable && file.kind != .file { Image(systemName: "play.circle") }
                }.padding(12).background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .buttonStyle(.plain).disabled(unavailable || url == nil || file.kind == .file)
        .task(id: "\(file.id)-\(store.blobRefreshToken)") { await load() }
        .fullScreenCover(isPresented: $preview) {
            if let url {
                RecordPreview(url: url, file: file, thumbnail: image)
            }
        }
    }

    private var icon: String {
        switch file.kind {
        case .image: return "photo"
        case .audio: return "waveform"
        case .video: return "video"
        case .file: return "doc"
        }
    }

    private func load() async {
        let source: URL?
        if let saved = file.saved {
            source = try? await store.runOnStorage { container -> URL? in
                guard try container.mediaBlobs.has(saved.sha256) else { return nil }
                return try container.mediaBlobs.blobURL(for: saved.sha256)
            }
        } else { source = file.temp?.url }
        guard !Task.isCancelled else { return }
        guard let source else { image = nil; url = nil; unavailable = true; return }
        if file.kind == .image, image == nil || source != url {
            let thumbnail = await Task.detached(priority: .utility) {
                ImageThumbnailLoader.loadThumbnail(at: source, maxPixelSize: 850)
            }.value
            guard !Task.isCancelled else { return }
            image = thumbnail
        }
        unavailable = file.kind == .image && image == nil
        url = source
    }
}

private struct RecordPreview: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let file: RecordAttachment
    let thumbnail: UIImage?
    @State private var large: UIImage?
    @State private var playbackFile: RecordTempFile?
    @State private var player: AVPlayer?
    @State private var failure = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let photo = large ?? thumbnail {
                PhotoLightboxSheet(items: [PhotoLightboxItem(id: file.id, image: photo)], initialIndex: 0) { dismiss() }
            } else {
                VStack {
                    Spacer()
                    if failure { Text("无法播放此附件").foregroundColor(.white) }
                    else if let player { VideoPlayer(player: player) }
                    else { ProgressView().tint(.white) }
                    Spacer()
                }.frame(maxWidth: .infinity)
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title).foregroundColor(.white).padding()
                }.accessibilityLabel("关闭")
            }
        }
        .task {
            let source = url, ext = file.ext
            if file.kind == .image {
                large = await Task.detached { ImageThumbnailLoader.loadThumbnail(at: source, maxPixelSize: 2400) }.value
            } else {
                do {
                    let copy = try await Task.detached { try RecordTempFile.copy(source, ext: ext) }.value
                    let asset = AVURLAsset(url: copy.url)
                    guard try await asset.load(.isPlayable) else { failure = true; return }
                    guard !Task.isCancelled else { return }
                    playbackFile = copy
                    let playback = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    player = playback
                    playback.play()
                } catch { failure = true }
            }
        }
        .onDisappear { player?.pause(); player = nil; playbackFile = nil }
    }
}

struct RecordVideoCamera: UIViewControllerRepresentable {
    let finish: (Result<RecordTempFile, Error>?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.movie.identifier]
        picker.cameraCaptureMode = .video
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (Result<RecordTempFile, Error>?) -> Void
        init(finish: @escaping (Result<RecordTempFile, Error>?) -> Void) { self.finish = finish }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard let url = info[.mediaURL] as? URL else { finish(nil); return }
            finish(Result { try RecordTempFile.copy(url, ext: "mov") })
        }
    }
}

/// Draft photos stay separate from persisted blobs until the record is saved.
struct RecordDraftPhotos: View {
    @ObservedObject var store: AppStore
    let images: [RecordAttachment]
    let remove: (String) -> Void
    @State private var gallery = MediaGallery<UIImage>()
    @State private var selection: RecordAttachment?

    var body: some View {
        JournalPhotoGrid(
            images: images, thumbnail: thumbnail,
            isLocal: { image in image.saved.map { gallery.present.contains($0.sha256) } ?? true },
            surfaceColor: store.palette.diarySurface, muteColor: store.palette.diaryMute,
            allowDelete: true,
            onTapPhoto: { index in
                guard images.indices.contains(index), thumbnail(images[index]) != nil else { return }
                dismissKeyboard()
                selection = images[index]
            },
            onDelete: { remove($0.id) }
        )
        .task(id: store.blobRefreshToken) {
            let items = images.compactMap(\.saved)
            guard !items.isEmpty, let blobs = try? await store.runOnStorage({ $0.mediaBlobs }) else { return }
            let loaded = await MediaGallery<UIImage>.load(items: items, blobs: blobs, cached: gallery.previews, size: 1000)
            if !Task.isCancelled { gallery = loaded }
        }
        .fullScreenCover(item: $selection) { selected in
            let items = images.compactMap { photo in
                thumbnail(photo).map { PhotoLightboxItem(id: photo.id, image: $0) }
            }
            PhotoLightboxSheet(items: items, initialIndex: items.firstIndex { $0.id == selected.id } ?? 0,
                               onRemove: remove) { selection = nil }
        }
    }

    private func thumbnail(_ image: RecordAttachment) -> UIImage? {
        image.preview ?? image.saved.flatMap { gallery.previews[$0.sha256] }
    }
}
