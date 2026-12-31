import AVFoundation
import ImageIO
import SwiftUI
import UIKit

struct HelpMediaView: View {
    let media: HelpTopic.Media
    let active: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loaded = false
    @State private var playable = false
    @State private var image: UIImage?

    private var play: Bool { active && scenePhase == .active && !reduceMotion }
    private var isVideo: Bool { ["mp4", "m4v", "mov"].contains(media.url.pathExtension) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if loaded && image == nil && !(playable && play) {
                Text(media.alt).font(.callout).foregroundStyle(.secondary)
            } else {
                ZStack {
                    if playable && play {
                        HelpVideo(url: media.url)
                    } else if let image {
                        if image.images != nil && play {
                            HelpAnimation(image: image)
                        } else {
                            Image(uiImage: image.images?.first ?? image).resizable().scaledToFit()
                        }
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
        }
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
            loaded = true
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
    guard count > 0 else { return nil }
    // Sample the whole loop. Bound retained thumbnails to 12 megapixels in total.
    let samples = min(count, 60)
    let edge = min(960, Int((12_000_000.0 / Double(samples)).squareRoot()))
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                   kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary
    var frames: [UIImage] = []
    var duration = 0.0
    for sample in 0..<samples {
        let index = sample * count / samples
        let span = (sample + 1) * count / samples - index
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return frames.first }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        duration += Double(span) * max(0.02, gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1)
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
