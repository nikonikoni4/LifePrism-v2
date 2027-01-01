import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var transferEnabled = false

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                Text("设置")
                    .font(.system(size: 29, weight: .bold))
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
                        subtitle: store.pairedCredential.map { _ in "已配对 Windows 电脑" } ?? "尚未配对 Windows 电脑",
                        destination: .settingsSync
                    )
                    Divider().padding(.leading, 56)
                    Toggle(isOn: $transferEnabled) {
                        HStack(spacing: 12) {
                            Image(systemName: "paperplane")
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundColor(palette.brand)
                                .frame(width: 34, height: 34)
                                .background(palette.soft, in: RoundedRectangle(cornerRadius: 10))
                            Text("启用文件传输")
                                .font(.system(size: 15.5, weight: .medium))
                                .foregroundColor(palette.ink)
                        }
                    }
                    .tint(palette.brand)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .accessibilityLabel("启用文件传输")
                    .accessibilityHint("在首页显示文件传输助手")
                    .accessibilityIdentifier("settings.transfer.enabled")
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "internaldrive",
                        title: "存储与媒体",
                        subtitle: "本地 SQLite 与媒体缓存（已排除 iCloud 备份）",
                        destination: .settingsStorage
                    )
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "paintbrush",
                        title: "个性化",
                        subtitle: "当前时段氛围：\(store.themePreference.label)",
                        destination: .settingsAppearance
                    )
                }

                sectionGroup("AI 服务") {
                    settingsRow(
                        icon: "sparkles",
                        title: "聊天模型",
                        subtitle: "BYOK 直连配置 · 密钥仅存本机 Keychain",
                        destination: .settingsLlm
                    )
                    Divider().padding(.leading, 56)
                    settingsRow(
                        icon: "mic",
                        title: "语音转文字",
                        subtitle: "Apple Speech · 本机识别与松手设置",
                        destination: .settingsVoice
                    )
                }

                sectionGroup("节点与诊断") {
                    settingsRow(
                        icon: "terminal",
                        title: "服务与诊断日志",
                        subtitle: "sync_seq=\(store.currentSyncSeq) · \(store.registeredSyncTableCount) 张同步表",
                        destination: .settingsDiagnostics
                    )
                }

                HStack {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                    Text("数据保存在此设备")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                    Spacer()
                    Text("iOS")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }
                .padding(.horizontal, 6)
                .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
        .background(palette.base.ignoresSafeArea())
    }

    private func sectionGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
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
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundColor(palette.ink)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.mute.opacity(0.65))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
