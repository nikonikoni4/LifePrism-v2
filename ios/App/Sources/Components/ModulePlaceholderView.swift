import SwiftUI

/// Unified V3 placeholder destination screen for modules whose backend/sync layer is live
/// while their dedicated mobile UI design is intentionally deferred beyond the 4-page MVP.
struct ModulePlaceholderView: View {
    let title: String
    let systemImage: String
    let subtitle: String
    let summaryBadge: String?
    let palette: LifePrismPalette

    init(
        title: String,
        systemImage: String,
        subtitle: String = "该模块后端存储与 17 表双向同步已就绪，移动端界面设计将在后续阶段补齐。",
        summaryBadge: String? = nil,
        palette: LifePrismPalette
    ) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.summaryBadge = summaryBadge
        self.palette = palette
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Spacer(minLength: 48)

                ZStack {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 64, height: 64)
                    Image(systemName: systemImage)
                        .font(.system(size: 27, weight: .medium))
                        .foregroundColor(palette.brand)
                }

                Text(title)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(palette.ink)

                if let badge = summaryBadge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(palette.brand)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(palette.soft)
                        )
                }

                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundColor(palette.mute)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.horizontal, 28)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 100)
        }
        .background(palette.base.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
