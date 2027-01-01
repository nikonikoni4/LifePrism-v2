import SwiftUI

// MARK: - Storage & Media Settings

struct StorageSettingsView: View {
    @ObservedObject var store: AppStore
    @State private var stats: AppStore.LocalStorageStats?
    @State private var errorText: String?

    var body: some View {
        Form {
            if let s = stats {
                Section("本机文件大小") {
                    LabeledContent("数据库与运行文件", value: formatBytes(s.dbBytes))
                    LabeledContent("媒体文件", value: "\(formatBytes(s.mediaBytes))（\(s.mediaCount) 个文件）")
                    LabeledContent("聊天会话快照", value: formatBytes(s.snapshotBytes))
                }

                Section("记录数量") {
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
                    Text(err).font(.subheadline).foregroundColor(.red)
                    Button("重新计算") { Task { await refresh() } }
                }
            } else {
                Section {
                    ProgressView("正在计算存储占用…")
                }
            }

            Section {
                DisclosureGroup("同步信息") {
                    LabeledContent("本机 ID", value: store.instanceId).textSelection(.enabled)
                    LabeledContent("同步序号", value: "\(store.currentSyncSeq)")
                    LabeledContent("同步表", value: "\(store.registeredSyncTableCount) 张")
                }
            } footer: {
                Text("本地数据库与媒体文件不参与 iCloud 备份。")
            }
        }
        .navigationTitle("存储与媒体")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(store.selectedTab)-\(store.dataVersion)-\(store.currentSyncSeq)") {
            guard store.selectedTab == .settings else { return }
            await refresh()
        }
    }

    private func refresh() async {
        errorText = nil
        do {
            let updated = try await store.loadStorageStats()
            guard !Task.isCancelled else { return }
            stats = updated
        } catch {
            guard !Task.isCancelled else { return }
            stats = nil
            errorText = error.localizedDescription
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1_000 { return "\(bytes) 字节" }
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
            Section("时段主题") {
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

            if store.themePreference == .auto {
                Section {
                    LabeledContent("清晨", value: "05:00 – 08:00")
                    LabeledContent("白天", value: "08:00 – 17:00")
                    LabeledContent("傍晚", value: "17:00 – 19:00")
                    LabeledContent("夜晚", value: "19:00 – 05:00")
                }
            }
        }
        .navigationTitle("个性化")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VoiceSettingsView: View {
    @AppStorage("lifeprism.dictation.send") private var direct = false

    var body: some View {
        Form {
            Section {
                LabeledContent("识别方式", value: "普通话 · 本机识别")
            } footer: {
                Text("需要麦克风、语音识别权限和本机语言支持。原声不保存、不上传，发送时只把文字交给当前模型。")
            }
            Section {
                Picker("松手后的操作", selection: $direct) {
                    Text("先编辑").tag(false)
                    Text("直接发送").tag(true)
                }.pickerStyle(.inline)
            } footer: {
                Text(direct
                     ? "上移取消。只发送这次识别的文字，保留原草稿。有待发图片时，先回填文字，确认后再发送。"
                     : "在聊天中长按说话，上移取消。松手后可修改文字，再点发送。")
            }
        }
        .navigationTitle("语音转文字")
        .navigationBarTitleDisplayMode(.inline)
    }
}
