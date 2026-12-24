import AVFoundation
import MediaContext
import SwiftUI
import UIKit

// MARK: - Global Keyboard Dismissal Helper

@MainActor
func dismissKeyboard() {
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil,
        from: nil,
        for: nil
    )
}

// MARK: - Apple Journal-Style Adaptive Photo Collage

struct JournalPhotoCollageView: View {
    let attachments: [MediaAttachment]
    let thumbnails: [String: UIImage]
    let localPresentShas: Set<String>
    let surfaceColor: Color
    let muteColor: Color
    let allowDelete: Bool
    var compact: Bool = false
    var maxVisibleCount: Int? = nil
    var onTapPhoto: ((Int) -> Void)? = nil
    var onDelete: ((MediaAttachment) -> Void)? = nil

    private var imageAttachments: [MediaAttachment] {
        attachments.filter { $0.mediaKind == .image }
    }

    private var otherAttachments: [MediaAttachment] {
        attachments.filter { $0.mediaKind != .image }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !imageAttachments.isEmpty {
                JournalPhotoGrid(
                    images: imageAttachments, thumbnail: { thumbnails[$0.sha256] },
                    isLocal: { localPresentShas.contains($0.sha256) },
                    surfaceColor: surfaceColor, muteColor: muteColor, allowDelete: allowDelete,
                    compact: compact, maxVisibleCount: maxVisibleCount, onTapPhoto: onTapPhoto, onDelete: onDelete
                )
            }

            if !otherAttachments.isEmpty {
                otherAttachmentStrip
            }
        }
    }

    private var otherAttachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(otherAttachments) { att in
                    HStack(spacing: 6) {
                        Image(systemName: att.mediaKind == .audio ? "waveform" : "doc")
                            .font(.caption)
                            .foregroundColor(muteColor)
                        Text("\(att.ext.uppercased()) · \(max(1, att.sizeBytes / 1024)) KB")
                            .font(.caption2.monospaced())
                            .foregroundColor(muteColor)
                        if allowDelete {
                            Button {
                                onDelete?(att)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(muteColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .continuous)
                            .fill(surfaceColor)
                    )
                }
            }
        }
    }
}

/// Also accepts unsaved draft photos, without creating database rows for a preview.
struct JournalPhotoGrid<Photo: Identifiable>: View {
    let images: [Photo]
    let thumbnail: (Photo) -> UIImage?
    let isLocal: (Photo) -> Bool
    let surfaceColor: Color
    let muteColor: Color
    let allowDelete: Bool
    var compact = false
    var maxVisibleCount: Int? = nil
    var onTapPhoto: ((Int) -> Void)? = nil
    var onDelete: ((Photo) -> Void)? = nil

    var body: some View {
        let limit = maxVisibleCount ?? images.count
        let visible = Array(images.prefix(limit))
        let overflow = max(0, images.count - visible.count)

        switch visible.count {
        case 1:
            photoTile(
                att: visible[0],
                index: 0,
                height: compact ? 168 : 228,
                cornerRadius: 16,
                overflowBadge: 0
            )

        case 2:
            HStack(spacing: 6) {
                photoTile(
                    att: visible[0],
                    index: 0,
                    height: compact ? 148 : 210,
                    cornerRadius: 14,
                    overflowBadge: 0
                )
                photoTile(
                    att: visible[1],
                    index: 1,
                    height: compact ? 148 : 210,
                    cornerRadius: 14,
                    overflowBadge: overflow
                )
            }

        case 3:
            let totalH: CGFloat = compact ? 174 : 236
            let halfH: CGFloat = (totalH - 6) / 2
            HStack(spacing: 6) {
                photoTile(
                    att: visible[0],
                    index: 0,
                    height: totalH,
                    cornerRadius: 14,
                    overflowBadge: 0
                )
                VStack(spacing: 6) {
                    photoTile(
                        att: visible[1],
                        index: 1,
                        height: halfH,
                        cornerRadius: 14,
                        overflowBadge: 0
                    )
                    photoTile(
                        att: visible[2],
                        index: 2,
                        height: halfH,
                        cornerRadius: 14,
                        overflowBadge: overflow
                    )
                }
            }

        default:
            let columns = [
                GridItem(.flexible(), spacing: 6),
                GridItem(.flexible(), spacing: 6),
            ]
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, att in
                    let isLast = idx == visible.count - 1
                    photoTile(
                        att: att,
                        index: idx,
                        height: compact ? 120 : 164,
                        cornerRadius: 14,
                        overflowBadge: isLast ? overflow : 0
                    )
                }
            }
        }
    }

    private func photoTile(
        att: Photo,
        index: Int,
        height: CGFloat,
        cornerRadius: CGFloat,
        overflowBadge: Int
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        return ZStack(alignment: .topTrailing) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .overlay(
                    Group {
                        if let img = thumbnail(att) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                        } else {
                            ZStack {
                                surfaceColor
                                VStack(spacing: 5) {
                                    Image(systemName: "photo")
                                        .font(.system(size: 20, weight: .light))
                                        .foregroundColor(muteColor.opacity(0.7))
                                    Text(isLocal(att) ? "加载中…" : "待同步图片")
                                        .font(.caption2)
                                        .foregroundColor(muteColor)
                                }
                            }
                        }
                    }
                )
                .clipped()
                .clipShape(shape)
                .overlay(
                    Group {
                        if overflowBadge > 0 {
                            shape
                                .fill(Color.black.opacity(0.45))
                                .overlay(
                                    Text("+\(overflowBadge)")
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundColor(.white)
                                )
                        }
                    }
                )
                .contentShape(shape)
                .onTapGesture { onTapPhoto?(index) }

            if allowDelete {
                Button {
                    onDelete?(att)
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.58))
                            .frame(width: 26, height: 26)
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.28), lineWidth: 0.7)
                            )
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white)
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除图片")
            }
        }
    }
}

// MARK: - Full-Screen Photo Lightbox Viewer

struct PhotoLightboxItem: Identifiable, Sendable {
    let id: String
    let image: UIImage
}

struct PhotoLightboxSheet: View {
    let items: [PhotoLightboxItem]
    let initialIndex: Int
    let onRemove: ((String) -> Void)?
    let onClose: () -> Void

    @State private var currentIndex: Int

    init(items: [PhotoLightboxItem], initialIndex: Int, onRemove: ((String) -> Void)? = nil,
         onClose: @escaping () -> Void) {
        self.onRemove = onRemove
        self.items = items
        let safeIdx = items.isEmpty ? 0 : min(max(0, initialIndex), items.count - 1)
        self.initialIndex = safeIdx
        self.onClose = onClose
        self._currentIndex = State(initialValue: safeIdx)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            if !items.isEmpty {
                TabView(selection: $currentIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        Image(uiImage: item.image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .automatic : .never))
            }

            HStack {
                if items.count > 1 {
                    Text("\(currentIndex + 1) / \(items.count)")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white.opacity(0.9))
                        .monospacedDigit()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.16)))
                }
                Spacer()
                if let onRemove, items.indices.contains(currentIndex) {
                    Button("移除") { onRemove(items[currentIndex].id); onClose() }
                        .foregroundColor(.white).padding(.horizontal, 12)
                }
                Button(action: onClose) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.2))
                            .frame(width: 34, height: 34)
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭预览")
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
        }
    }
}

// MARK: - Native Camera Capture Sheet

struct CameraImagePickerSheet: View {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    @State private var unavailableReason: String?
    @State private var permissionChecked = false

    var body: some View {
        Group {
            if let reason = unavailableReason {
                NavigationStack {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.slash")
                            .font(.system(size: 36, weight: .light))
                            .foregroundColor(.secondary)
                        Text(reason)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .navigationTitle("拍照")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭", action: onCancel)
                        }
                    }
                }
            } else if permissionChecked {
                CameraPickerRepresentable(onCapture: onCapture, onCancel: onCancel)
                    .ignoresSafeArea()
            } else {
                ZStack {
                    Color.black.ignoresSafeArea()
                    ProgressView().tint(.white)
                }
            }
        }
        .onAppear {
            verifyCameraAccess()
        }
    }

    private func verifyCameraAccess() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            unavailableReason = "当前设备不支持拍照，请改用相册选择图片。"
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permissionChecked = true
        case .notDetermined:
            Task { @MainActor in
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted {
                    permissionChecked = true
                } else {
                    unavailableReason = "未授予相机权限，请在系统设置中开启，或改用相册选择图片。"
                }
            }
        default:
            unavailableReason = "未授予相机权限，请在系统设置中开启，或改用相册选择图片。"
        }
    }
}

private struct CameraPickerRepresentable: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (UIImage) -> Void
        let onCancel: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image)
            } else {
                onCancel()
            }
        }
    }
}
