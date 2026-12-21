import SwiftUI

// MARK: - Storage & Media Settings

struct StorageSettingsView: View {
    @ObservedObject var store: AppStore
    @State private var stats: AppStore.LocalStorageStats?
    @State private var errorText: String?

    var body: some View {
        Form {
            Section("本机存储概览") {
                LabeledContent("数据隔离策略", value: "仅本机（已排除 iCloud 备份）")
                LabeledContent("本地实例 ID", value: store.instanceId)
                LabeledContent("同步序号 (sync_seq)", value: "\(store.currentSyncSeq)")
                LabeledContent("已注册同步表", value: "\(store.registeredSyncTableCount) 张")
            }

            if let s = stats {
                Section("磁盘空间占用") {
                    LabeledContent("SQLite 数据库", value: formatBytes(s.dbBytes))
                    LabeledContent("媒体二进制缓存", value: "\(formatBytes(s.mediaBytes))（\(s.mediaCount) 个文件）")
                    LabeledContent("聊天会话快照", value: formatBytes(s.snapshotBytes))
                }

                Section("本地活跃记录统计") {
                    LabeledContent("日记", value: "\(s.diaryCount) 篇")
                    LabeledContent("心情记录", value: "\(s.moodCount) 条")
                    LabeledContent("自定义记录", value: "\(s.recordCount) 条")
                    LabeledContent("承诺", value: "\(s.commitmentCount) 项")
                    LabeledContent("时段记录", value: "\(s.timeBlockCount) 条")
                    LabeledContent("电脑活动片段（只读）", value: "\(s.activityCount) 条")
                    LabeledContent("聊天会话", value: "\(s.chatSessionCount) 个")
                }
            } else if let err = errorText {
                Section {
                    Text(err).font(.caption).foregroundColor(.red)
                }
            } else {
                Section {
                    ProgressView("正在计算存储占用…")
                }
            }
        }
        .navigationTitle("存储与媒体")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(store.selectedTab)-\(store.dataVersion)-\(store.currentSyncSeq)") {
            guard store.selectedTab == .settings else { return }
            do {
                stats = try await store.loadStorageStats()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.countStyle = .file
        return fmt.string(fromByteCount: bytes)
    }
}

// MARK: - Appearance & Time-of-Day Atmosphere Settings

struct AppearanceSettingsView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Form {
            Section("首页天空与全局时段主题") {
                SkyCanvasView(phase: store.resolvedPhase)
                    .frame(height: 140)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))

                Picker("时段模式", selection: $store.themePreference) {
                    ForEach(ThemePhasePreference.allCases) { pref in
                        Text(pref.label).tag(pref)
                    }
                }
                .pickerStyle(.inline)
            }

            Section {
                Text("「自动跟随时间」与 Windows 端采用相同时段规则：清晨（05:00–08:00）、白天（08:00–17:00）、傍晚（17:00–19:00）、夜晚（19:00–05:00）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("个性化")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Voice Settings Placeholder

struct VoiceSettingsPlaceholderView: View {
    let palette: LifePrismPalette

    var body: some View {
        ModulePlaceholderView(
            title: "语音转文字",
            systemImage: "mic",
            subtitle: "当前 MVP 已开放「首页长按聊天按钮」与「聊天页长按屏幕」的真实录音采集与蓝渐变声波视觉效果；本地或在线语音转文字（ASR）配置项将在下一阶段补齐。",
            summaryBadge: "录音视觉效果已就绪 · ASR 留白",
            palette: palette
        )
    }
}
