import PhotosUI
import SwiftUI

/// Shared photo actions on the left, page-specific controls on the right.
struct JournalEditorToolbar<Trailing: View>: View {
    let busy: Bool
    let typing: Bool
    let dismissInput: () -> Void
    let add: ([JournalPhotoSource]) async -> Void
    var more: (() -> Void)? = nil
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.colorScheme) private var scheme
    @State private var selection: [PhotosPickerItem] = []
    @State private var camera = false

    private var dark: Bool { scheme == .dark }
    private var ink: Color { Color(lpHex: dark ? "f2eadb" : "3e5148") }

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: more == nil ? 3 : 0) {
                PhotosPicker(selection: $selection, maxSelectionCount: 9, selectionBehavior: .ordered, matching: .images) {
                    Group {
                        if busy { ProgressView().tint(ink) }
                        else { Image(systemName: "photo.on.rectangle.angled") }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(busy ? "正在处理图片" : "从相册添加图片")
                Button {
                    dismissInput()
                    camera = true
                } label: {
                    Image(systemName: "camera")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("拍照添加图片")
                if let more {
                    Button {
                        dismissInput()
                        more()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }.accessibilityLabel("更多操作")
                }
            }
            .disabled(busy)
            .font(.system(size: 19))
            .foregroundColor(ink)
            .padding(.horizontal, more == nil ? 7 : 3)
            .padding(.vertical, 2)
            .background(
                LinearGradient(colors: dark
                    ? [Color(lpHex: "34312d"), Color(lpHex: "292723")]
                    : [.white, Color(lpHex: "f8f7f2")],
                    startPoint: .topLeading, endPoint: .bottomTrailing),
                in: Capsule()
            )
            .overlay(Capsule().strokeBorder(ink.opacity(0.12), lineWidth: 0.8))
            .shadow(color: .black.opacity(dark ? 0.13 : 0.06), radius: 4, y: 2)

            Spacer(minLength: 0)
            trailing()
                .font(.system(size: 14))
                .foregroundColor(Color(lpHex: dark ? "e2d9c9" : "5a635c"))
            if typing {
                Button(action: dismissInput) {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 17))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("收起键盘")
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 10)
        .sheet(isPresented: $camera) {
            CameraImagePickerSheet(onCapture: { image in
                camera = false
                Task { await add([.camera(image)]) }
            }, onCancel: { camera = false })
        }
        .onChange(of: selection) { items in
            guard !items.isEmpty else { return }
            selection = []
            dismissInput()
            Task { await add(items.map(JournalPhotoSource.library)) }
        }
    }
}
