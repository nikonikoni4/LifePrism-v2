import AVFoundation
import ImageIO
import SwiftUI
import UIKit

struct HelpMediaView: View {
    let media: HelpTopic.Media
    let active: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playable = false
    @State private var image: UIImage?

    private var play: Bool { active && scenePhase == .active && !reduceMotion }
    private var isVideo: Bool { ["mp4", "m4v", "mov"].contains(media.url.pathExtension) }

    var body: some View {
        ZStack {
            if isVideo && playable && play {
                HelpVideo(url: media.url)
            } else if let image {
                if image.images != nil && play {
                    HelpAnimation(image: image)
                } else {
                    Image(uiImage: image.images?.first ?? image).resizable().scaledToFit()
                }
            } else {
                Text(media.alt).font(.callout).foregroundStyle(.secondary).padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(media.alt)
        .task(id: media.url) {
            if isVideo {
                let asset = AVURLAsset(url: media.url)
                playable = (try? await asset.load(.isPlayable)) == true
            } else {
                let url = media.url
                image = await Task.detached(priority: .userInitiated) {
                    loadHelpImage(url)
                }.value
            }
        }
    }
}

// Bundled GIFs are short, bounded previews. Large animations should use the streaming video path.
private func loadHelpImage(_ url: URL) -> UIImage? {
    guard url.pathExtension == "gif",
          let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        return UIImage(contentsOfFile: url.path)
    }
    let count = CGImageSourceGetCount(source)
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                   kCGImageSourceThumbnailMaxPixelSize: 640] as CFDictionary
    var frames: [UIImage] = []
    var duration = 0.0
    for index in 0..<(count > 60 ? 1 : count) {
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return frames.first }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        duration += max(0.02, gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1)
        frames.append(UIImage(cgImage: frame))
    }
    return frames.count > 1 ? UIImage.animatedImage(with: frames, duration: duration) : frames.first
}

private struct HelpAnimation: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) { view.image = image }
}

private struct HelpVideo: UIViewRepresentable {
    let url: URL

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        let player = AVQueuePlayer()
        var looper: AVPlayerLooper?
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.player.isMuted = true
        view.looper = AVPlayerLooper(player: view.player, templateItem: AVPlayerItem(url: url))
        (view.layer as? AVPlayerLayer)?.player = view.player
        view.player.play()
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {}

    static func dismantleUIView(_ view: PlayerView, coordinator: ()) {
        view.player.pause()
        view.looper?.disableLooping()
        view.player.removeAllItems()
    }
}
