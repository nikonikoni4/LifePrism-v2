import LifePrismAdapters
import LifePrismBootstrap
import LifePrismShared
import MediaContext
import RecordsContext
import SwiftUI
import UIKit

// MARK: - Downsampled Local Photo View for Home Widgets

private struct HomeRecordPhotoView: View {
    @ObservedObject var store: AppStore
    let attachment: MediaAttachment
    let maxPixelSize: Int
    let palette: LifePrismPalette

    @State private var image: UIImage?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    palette.soft
                    if unavailable {
                        Image(systemName: "photo")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(palette.mute.opacity(0.65))
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
            }
        }
        .task(id: "\(attachment.id)-\(store.blobRefreshToken)") {
            await loadPhoto()
        }
    }

    private func loadPhoto() async {
        let sha = attachment.sha256
        let url: URL? = try? await store.runOnStorage { container in
            guard try container.mediaBlobs.has(sha) else { return nil }
            return try container.mediaBlobs.blobURL(for: sha)
        }
        guard !Task.isCancelled else { return }
        guard let url else {
            image = nil
            unavailable = true
            return
        }
        let targetPixels = maxPixelSize
        let decoded = await Task.detached(priority: .utility) {
            ImageThumbnailLoader.loadThumbnail(at: url, maxPixelSize: targetPixels)
        }.value
        guard !Task.isCancelled else { return }
        image = decoded
        unavailable = (decoded == nil)
    }
}

// MARK: - Scheme A Custom Record Home Widget Card

struct HomeRecordWidgetCard: View {
    @ObservedObject var store: AppStore
    let snapshot: HomeRecordWidgetSnapshot
    let todayKey: String
    let isWide: Bool
    let palette: LifePrismPalette
    let onTap: () -> Void
    let onReconfigure: () -> Void

    private var type: CustomRecordType { snapshot.type }
    private var config: HomeRecordWidgetConfig { snapshot.config }
    private var typeColor: Color { Color(lpHex: type.color) }
    private var tintColor: Color {
        typeColor.opacity(palette.phase.isDark ? 0.18 : 0.09)
    }
    private var archivedBadge: String? {
        type.archived ? "已归档" : nil
    }

    private func timestampText(occurredAt: String, localDateKey: String) -> String {
        let clock = DateFormatters.localClockString(fromUtcIso: occurredAt)
        if localDateKey == todayKey {
            return "今天 \(clock)"
        }
        let suffix = String(localDateKey.dropFirst(5)).replacingOccurrences(of: "-", with: "/")
        return "\(suffix) \(clock)"
    }

    var body: some View {
        if snapshot.issue == .trendFieldDeactivated {
            deactivatedTrendCard
        } else if !isWide && (snapshot.isPurePhoto || snapshot.isMixedPhoto),
                  let coverPhoto = snapshot.latestPhotos.first,
                  let latest = snapshot.latestEntry {
            halfWidthPhotoCoverCard(photo: coverPhoto, latest: latest)
        } else if isWide && snapshot.isPurePhoto,
                  let coverPhoto = snapshot.latestPhotos.first,
                  let latest = snapshot.latestEntry {
            fullWidthPurePhotoCard(photo: coverPhoto, latest: latest)
        } else {
            standardCard
        }
    }

    // MARK: - 1. Deactivated Trend Field State

    private var deactivatedTrendCard: some View {
        HomeCardFrame(
            title: type.name,
            systemImage: type.recordSymbol,
            accentColor: typeColor,
            tintColor: tintColor,
            badgeText: archivedBadge,
            palette: palette,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 8) {
                Text("趋势字段已停用")
                    .font(.system(size: isWide ? 18 : 16.5, weight: .semibold, design: .serif))
                    .foregroundColor(palette.ink)
                    .lineLimit(2)

                Spacer(minLength: isWide ? 2 : 8)

                Button(action: onReconfigure) {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("重新配置")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(palette.brand)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule(style: .continuous)
                            .fill(palette.soft)
                    )
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: isWide ? nil : 96, alignment: .topLeading)
        }
    }

    // MARK: - 2. Scheme A Half-Width Full-Bleed Photo Cover Card

    private func halfWidthPhotoCoverCard(photo: MediaAttachment, latest: CustomRecord) -> some View {
        let photoCount = snapshot.latestPhotos.count
        let timeStr = timestampText(
            occurredAt: latest.occurredAt,
            localDateKey: snapshot.latestLocalDateKey ?? todayKey
        )
        let metaLine = type.archived ? "\(timeStr) · 已归档" : timeStr

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: type.recordSymbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                Text(type.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
                Spacer(minLength: 4)
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 24, height: 24)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                }
            }

            Spacer(minLength: 8)

            VStack(alignment: .leading, spacing: 5) {
                if snapshot.isMixedPhoto && !snapshot.headline.isEmpty {
                    Text(snapshot.headline)
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1)
                }

                HStack(spacing: 5) {
                    Text(metaLine)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .monospacedDigit()
                        .shadow(color: .black.opacity(0.45), radius: 3, x: 0, y: 1)
                    Spacer(minLength: 2)
                    if photoCount > 1 {
                        HStack(spacing: 3) {
                            Image(systemName: "photo")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("\(photoCount)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundColor(.white.opacity(0.95))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.48))
                        )
                        .fixedSize()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, minHeight: 158, alignment: .topLeading)
        .background {
            ZStack {
                Color(lpHex: "#1b2430")
                HomeRecordPhotoView(store: store, attachment: photo, maxPixelSize: 520, palette: palette)
                LinearGradient(
                    stops: [
                        .init(color: Color(lpHex: "#0a1018").opacity(0.52), location: 0.0),
                        .init(color: Color(lpHex: "#0a1018").opacity(0.08), location: 0.40),
                        .init(color: Color(lpHex: "#0a1018").opacity(0.88), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: palette.cardShadow, radius: 10, x: 0, y: 3)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture(perform: onTap)
    }

    // MARK: - 3. Scheme A Full-Width Pure-Photo Hero + Extension Panel

    private func fullWidthPurePhotoCard(photo: MediaAttachment, latest: CustomRecord) -> some View {
        let photoCount = snapshot.latestPhotos.count
        let timeStr = timestampText(
            occurredAt: latest.occurredAt,
            localDateKey: snapshot.latestLocalDateKey ?? todayKey
        )

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: type.recordSymbol)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                    Text(type.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if type.archived {
                        Text("已归档")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.black.opacity(0.45))
                            )
                    }
                    Spacer(minLength: 4)
                    if photoCount > 1 {
                        HStack(spacing: 3) {
                            Image(systemName: "photo")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(photoCount) 张")
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundColor(.white.opacity(0.95))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.48))
                        )
                    }
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 24, height: 24)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if !snapshot.highlightsText.isEmpty {
                        Text(snapshot.highlightsText)
                            .lineLimit(1)
                        Text("·")
                    }
                    Text(timeStr)
                        .monospacedDigit()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white.opacity(0.92))
                .shadow(color: .black.opacity(0.42), radius: 3, x: 0, y: 1)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 158, maxHeight: 158, alignment: .topLeading)
            .background {
                ZStack {
                    Color(lpHex: "#1b2430")
                    HomeRecordPhotoView(store: store, attachment: photo, maxPixelSize: 820, palette: palette)
                    LinearGradient(
                        stops: [
                            .init(color: Color(lpHex: "#0a1018").opacity(0.48), location: 0.0),
                            .init(color: Color(lpHex: "#0a1018").opacity(0.08), location: 0.45),
                            .init(color: Color(lpHex: "#0a1018").opacity(0.78), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .clipped()

            extensionSection(showDivider: false)
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [palette.card, tintColor],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(palette.line.opacity(palette.phase.isDark ? 0.45 : 0.65), lineWidth: 0.7)
        )
        .shadow(color: palette.cardShadow, radius: 10, x: 0, y: 3)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture(perform: onTap)
    }

    // MARK: - 4. Standard Paper Card (Text / Numeric / Empty / Full-Width Mixed Photo)

    private var standardCard: some View {
        let showRightThumb = isWide && snapshot.isMixedPhoto && !snapshot.latestPhotos.isEmpty
        return HomeCardFrame(
            title: type.name,
            systemImage: type.recordSymbol,
            accentColor: typeColor,
            tintColor: tintColor,
            badgeText: archivedBadge,
            palette: palette,
            onTap: onTap
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        if let tf = snapshot.trendField, snapshot.latestEntry != nil {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(snapshot.headline)
                                    .font(.system(size: isWide ? 26 : 23, weight: .semibold, design: .serif))
                                    .foregroundColor(palette.ink)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                if !tf.unit.isEmpty {
                                    Text(tf.unit)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(palette.mute)
                                }
                            }
                        } else {
                            Text(snapshot.headline)
                                .font(.system(size: isWide ? 19 : 17, weight: .semibold, design: .serif))
                                .foregroundColor(palette.ink)
                                .lineLimit(isWide ? 1 : 2)
                        }

                        if !snapshot.excerpt.isEmpty && (isWide || snapshot.trendField != nil) {
                            Text(snapshot.excerpt)
                                .font(.system(size: 12.5))
                                .foregroundColor(palette.mute)
                                .lineSpacing(3)
                                .lineLimit(2)
                        } else if snapshot.latestEntry == nil {
                            Text("轻点进入记录")
                                .font(.system(size: 12))
                                .foregroundColor(palette.mute)
                                .lineLimit(1)
                        }

                        if !isWide {
                            Spacer(minLength: 8)
                        }

                        if let latest = snapshot.latestEntry {
                            let timeStr = timestampText(
                                occurredAt: latest.occurredAt,
                                localDateKey: snapshot.latestLocalDateKey ?? todayKey
                            )
                            HStack(spacing: 5) {
                                if !snapshot.highlightsText.isEmpty {
                                    Text(snapshot.highlightsText)
                                        .foregroundColor(palette.text)
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                    Text("·")
                                }
                                Text(timeStr)
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .font(.system(size: 11.5))
                            .foregroundColor(palette.mute)
                            .padding(.top, isWide ? 2 : 0)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if showRightThumb, let firstPhoto = snapshot.latestPhotos.first {
                        ZStack(alignment: .bottomTrailing) {
                            HomeRecordPhotoView(
                                store: store,
                                attachment: firstPhoto,
                                maxPixelSize: 280,
                                palette: palette
                            )
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                            if snapshot.latestPhotos.count > 1 {
                                Text("+\(snapshot.latestPhotos.count - 1)")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(Color.black.opacity(0.68))
                                    )
                                    .padding(4)
                            }
                        }
                        .frame(width: 72, height: 72)
                    }
                }
                .frame(minHeight: isWide ? nil : 96, alignment: .topLeading)

                if isWide {
                    extensionSection(showDivider: true)
                }
            }
        }
    }

    // MARK: - Wide Extension Section (Recent 3 / Trend Sparkline / Recent 3 Photos)

    @ViewBuilder
    private func extensionSection(showDivider: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showDivider {
                Divider()
                    .background(typeColor.opacity(0.2))
            }

            HStack {
                Text(config.mode.displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(palette.ink)
                Spacer()
                Text("近 \(config.days) 天")
                    .font(.system(size: 12))
                    .foregroundColor(palette.mute)
            }

            switch config.mode {
            case .recent:
                if snapshot.recentItems.isEmpty {
                    Text("近 \(config.days) 天暂无记录")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(snapshot.recentItems) { item in
                            HStack(spacing: 8) {
                                Text(timestampText(occurredAt: item.occurredAt, localDateKey: item.localDateKey))
                                    .font(.system(size: 11))
                                    .foregroundColor(palette.mute)
                                    .monospacedDigit()
                                    .frame(width: 70, alignment: .leading)
                                Text(item.title)
                                    .font(.system(size: 12.5))
                                    .foregroundColor(palette.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let photo = item.firstPhoto {
                                    HomeRecordPhotoView(
                                        store: store,
                                        attachment: photo,
                                        maxPixelSize: 96,
                                        palette: palette
                                    )
                                    .frame(width: 24, height: 24)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                }
                            }
                        }
                    }
                }

            case .trend:
                if snapshot.trendValues.count > 1 {
                    RecordLine(
                        values: snapshot.trendValues,
                        selected: snapshot.trendValues.count - 1,
                        color: typeColor
                    )
                    .frame(height: 52)
                } else {
                    Text("至少两次有数值的记录才能显示趋势")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                }

            case .photos:
                if snapshot.recentPhotos.isEmpty {
                    Text("这段时间没有照片")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                } else {
                    HStack(spacing: 7) {
                        ForEach(snapshot.recentPhotos) { photo in
                            HomeRecordPhotoView(
                                store: store,
                                attachment: photo,
                                maxPixelSize: 320,
                                palette: palette
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 76)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }
        }
    }
}
