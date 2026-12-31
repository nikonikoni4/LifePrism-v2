import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: AppStore

    private var palette: LifePrismPalette { store.palette }
    @AppStorage("lifeprism.dictation.send") private var directVoice = false

    private var syncStatus: String {
        if !store.syncConflictReviews.isEmpty { return "\(store.syncConflictReviews.count) 篇日记有待处理的冲突" }
        return store.pairedCredential == nil ? "连接 Windows 电脑" : "已配对 Windows 电脑"
    }

    private var modelStatus: String {
        guard let current = store.models.first(where: { $0.selectedModel != nil }) else {
            return "添加模型或从电脑导入"
        }
        return current.hasKey ? (current.selectedModel ?? current.name) : "待填写 API 密钥"
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                Text("设置")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                    .foregroundColor(palette.ink)
                    .padding(.top, 12)
                    .padding(.horizontal, 4)

                if let warning = store.keychainWarning {
                    Button {
                        store.push(.settingsSync, in: .settings)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(palette.warning)
                            Text(warning)
                                .font(.caption)
                                .foregroundColor(palette.ink)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(palette.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(palette.warning.opacity(0.45), lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }

                sectionGroup("系统与同步") {
                    settingsRow(
                        icon: "arrow.triangle.2.circlepath",
                        title: "配对与同步",
                        subtitle: syncStatus,
                        destination: .settingsSync
                    )
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "internaldrive",
                        title: "存储与媒体",
                        subtitle: "本机文件大小与记录数量",
                        destination: .settingsStorage
                    )
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "paintbrush",
                        title: "个性化",
                        subtitle: store.themePreference.label,
                        destination: .settingsAppearance
                    )
                }

                sectionGroup("AI 服务") {
                    settingsRow(
                        icon: "sparkles",
                        title: "聊天模型",
                        subtitle: modelStatus,
                        destination: .settingsLlm
                    )
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "mic",
                        title: "语音转文字",
                        subtitle: directVoice ? "松手直接发送" : "松手先编辑",
                        destination: .settingsVoice
                    )
                }

                sectionGroup("故障排查") {
                    settingsRow(
                        icon: "terminal",
                        title: "服务与诊断日志",
                        subtitle: "查看连接状态与运行日志",
                        destination: .settingsDiagnostics
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .background(palette.base.ignoresSafeArea())
    }

    private func sectionGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .accessibilityAddTraits(.isHeader)
                .foregroundColor(palette.mute)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                content()
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(palette.card)
                    .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
            )
        }
    }

    private func settingsRow(
        icon: String,
        title: String,
        subtitle: String,
        destination: AppDestination
    ) -> some View {
        Button {
            store.push(destination, in: .settings)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundColor(palette.brand)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundColor(palette.ink)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundColor(palette.mute)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.mute.opacity(0.65))
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
