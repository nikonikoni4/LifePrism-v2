import LifePrismSyncCore
import SwiftUI

struct SyncView: View {
    @ObservedObject var vm: AppViewModel
    @State private var manualURLOverride: String = ""

    var body: some View {
        NavigationStack {
            Form {
                if let warning = vm.keychainWarning {
                    Section("凭据警告") {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                if let banner = vm.lastErrorBanner {
                    Section("最近错误") {
                        Text(banner)
                            .font(.caption.monospaced())
                            .foregroundColor(.red)
                    }
                }

                Section("已配对的 Windows 宿主") {
                    if let cred = vm.pairedCredential {
                        LabeledContent("Host ID", value: cred.hostInstanceId)
                        LabeledContent("地址", value: cred.baseUrl)
                        LabeledContent("固定指纹", value: "\(cred.pinnedCertFingerprint.prefix(16))…")
                        TextField("临时覆盖地址 (可选 https://IP:Port)", text: $manualURLOverride)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    } else {
                        Text("尚未配对 Windows 宿主。请先前往「配对」页完成配对。")
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Button {
                        Task {
                            await vm.runSync(overrideBaseURL: manualURLOverride)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if vm.isSyncing {
                                ProgressView()
                                    .padding(.trailing, 8)
                                Text("正在双向同步…")
                            } else {
                                Label("立即双向同步", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(vm.pairedCredential == nil || vm.isSyncing)

                    if vm.isSyncing {
                        Button("取消当前同步", role: .destructive) {
                            vm.cancelActiveSync()
                        }
                    }
                }

                if let summary = vm.lastSyncSummary {
                    Section("上次同步结果") {
                        LabeledContent("收敛状态", value: Self.convergenceLabel(summary))
                        LabeledContent("同步轮次", value: "\(summary.rounds)")
                        LabeledContent("拉取页数 / 推送页数", value: "\(summary.pullPages) / \(summary.pushPages)")
                        LabeledContent("拉取行数 / 本地变更", value: "\(summary.pulledRows) / \(summary.localMutated)")
                        LabeledContent("推送行数 / 远端变更", value: "\(summary.pushedRows) / \(summary.remoteMutated)")
                        LabeledContent("下载媒体", value: "\(summary.blobsDownloaded) 个 (\(summary.bytesDownloaded) B)")
                        LabeledContent("上传媒体", value: "\(summary.blobsUploaded) 个 (\(summary.bytesUploaded) B)")
                        if summary.blobsSkippedMissing > 0 {
                            LabeledContent("待对端补齐媒体", value: "\(summary.blobsSkippedMissing) 个 (404)")
                        }
                    }
                }

                Section("本机状态") {
                    LabeledContent("iOS Instance ID", value: vm.instanceId)
                    LabeledContent("Local sync_seq", value: "\(vm.currentSyncSeq)")
                    LabeledContent("活跃日记 / 未解冲突", value: "\(vm.diaries.count) / \(vm.conflicts.count)")
                }
            }
            .navigationTitle("局域网同步")
        }
    }

    private static func convergenceLabel(_ summary: SyncSummary) -> String {
        if !summary.converged {
            switch summary.stopReason {
            case .pullPageLimit, .pushPageLimit:
                return "已分批保存进度，请再次点击同步继续 ⚠️"
            case .roundLimit, .converged:
                return "未完全收敛 ⚠️"
            }
        }
        if summary.blobsSkippedMissing > 0 {
            return "元数据已收敛，\(summary.blobsSkippedMissing) 个媒体待补齐 ⚠️"
        }
        return "已收敛 ✅"
    }
}
