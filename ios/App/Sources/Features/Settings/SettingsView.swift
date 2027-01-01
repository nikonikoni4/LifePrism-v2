import LifePrismBootstrap
import SwiftUI

struct SettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage("lifeprism.dictation.send") private var sendOnRelease = false
    @AppStorage(TransferPreference.enabledKey, store: TransferPreference.store) private var transferEnabled = false

    private var palette: LifePrismPalette { store.palette }
    private var sync: SyncPresentation { SyncPresentation(channel: store.activeSyncChannel, store: store) }

    private var syncValue: String {
        if store.unresolvedConflictCount > 0 { return "\(store.unresolvedConflictCount) 条日记冲突" }
        if store.keychainWarning != nil { return "配对异常" }
        if store.storageStatusUnavailable { return "无法读取云端连接" }
        if store.storageStatus?.canRetryGrant == true { return "云端连接未完成" }
        let status = sync
        if status.phase == .disconnected { return "未连接" }
        if status.phase.needsHelp || status.phase == .working || status.phase == .retiring { return status.phase.title }
        return status.channel.title + " · " + status.phase.title
    }

    private var hasProblem: Bool {
        store.unresolvedConflictCount > 0 || store.keychainWarning != nil || store.storageStatusUnavailable
            || store.storageStatus?.canRetryGrant == true || sync.phase.needsHelp
    }

    var body: some View {
        List {
            Section {
                row("设备与同步", "arrow.triangle.2.circlepath", "#366697", .settingsSync,
                    value: syncValue, alert: hasProblem)
                    .accessibilityIdentifier("settings.sync")
                Toggle(isOn: $transferEnabled) {
                    HStack(spacing: 12) {
                        Image(systemName: "paperplane").font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white).frame(width: 30, height: 30)
                            .background(palette.brand.gradient, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityHidden(true)
                        Text("启用文件传输")
                    }.frame(minHeight: 38)
                }
                .settingsInsets()
                .accessibilityHint("在首页显示文件传输助手")
                .accessibilityIdentifier("settings.transfer.enabled")
                row("存储与媒体", "internaldrive.fill", "#4a8984", .settingsStorage)
            } header: { heading("设备与数据") }
            .listRowBackground(palette.card)

            Section {
                row("个性化", "paintbrush.fill", "#b87042", .settingsAppearance,
                    value: store.themePreference == .auto ? "跟随时间" : store.themePreference.label)
                row("聊天模型", "sparkles", "#7866a8", .settingsLlm)
                row("语音转文字", "waveform", "#4a82ab", .settingsVoice,
                    value: sendOnRelease ? "直接发送" : "先编辑")
            } header: { heading("使用偏好") }
            .listRowBackground(palette.card)

            Section {
                row("诊断日志", "waveform.path.ecg", "#647585", .settingsDiagnostics)
            }.listRowBackground(palette.card)
        }
        .settingsPage(palette)
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.large)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.medium)).foregroundStyle(palette.mute)
    }

    private func row(_ title: String, _ symbol: String, _ color: String, _ page: AppDestination,
                     value: String? = nil, alert: Bool = false) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white).frame(width: 30, height: 30)
                    .background(Color(lpHex: color).gradient, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                if let value {
                    SettingsValue(title: title, value: value, color: alert ? palette.danger : palette.mute,
                                  valueFont: .subheadline)
                } else { Text(title) }
            }.frame(minHeight: 38)
        }.settingsInsets()
    }
}

struct SettingsValue: View {
    let title: String
    let value: String
    let color: Color
    var valueFont: Font = .body

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(title).fixedSize()
                Spacer(minLength: 0)
                Text(value).font(valueFont).foregroundStyle(color).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(value).font(.subheadline).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension View {
    func settingsInsets() -> some View {
        listRowInsets(EdgeInsets(top: 9, leading: 17, bottom: 9, trailing: 17))
    }

    @ViewBuilder func settingsPage(_ palette: LifePrismPalette, compactTop: Bool = false) -> some View {
        let page = self.listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.base.ignoresSafeArea())
            .foregroundStyle(palette.ink)
            .tint(palette.brand)
        if #available(iOS 17, *) {
            if compactTop {
                page.listSectionSpacing(14).contentMargins(.top, 15, for: .scrollContent)
            } else {
                page.listSectionSpacing(14)
            }
        } else { page }
    }
}
