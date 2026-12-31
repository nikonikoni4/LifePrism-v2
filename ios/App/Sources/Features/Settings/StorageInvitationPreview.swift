#if targetEnvironment(simulator)
import SwiftUI

/// Isolated interaction preview. Never claims a real grant or writes settings.
struct StorageInvitationPreview: View {
    private enum Step { case idle, connecting, failed, ready, synced }
    @State private var step = Step.idle
    @State private var showOffer = true
    @State private var offline = ProcessInfo.processInfo.arguments.contains("-PreviewOffline")

    var body: some View {
        NavigationStack {
            List {
                if step == .failed {
                    Section {
                        Label("无法连接存储桶，原设置已保留。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                        Button("重试") { connect() }
                    }
                }
                Section("同步方式") {
                    LabeledContent("云端同步", value: cloudStatus)
                    LabeledContent("局域网同步", value: "已配对")
                }
                Section("已配对电脑") {
                    Label("书房电脑", systemImage: "desktopcomputer")
                    if step == .connecting {
                        ProgressView("正在检测连接并加入…")
                    } else if step == .ready || step == .synced {
                        Button("立即同步") { step = .synced }
                    } else if step != .failed {
                        Button("从已配对电脑导入") { showOffer = true }
                    }
                }
            }
            .navigationTitle("设备与同步")
            .alert("接入云端同步？", isPresented: $showOffer) {
                Button("接受并连接") { connect() }
                Button("拒绝", role: .cancel) {}
            } message: {
                Text("已配对的「书房电脑」邀请你加入「个人记录」。这台 iPhone 将能读取历史记录并上传更改。")
            }
        }
        .preferredColorScheme(ProcessInfo.processInfo.arguments.contains("-PreviewDark") ? .dark : .light)
    }

    private var cloudStatus: String {
        switch step {
        case .idle, .failed: return "未连接"
        case .connecting: return "连接中"
        case .ready: return "已连接"
        case .synced: return "刚刚同步"
        }
    }

    private func connect() {
        step = .connecting
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            step = offline ? .failed : .ready
            offline = false
        }
    }
}
#endif
