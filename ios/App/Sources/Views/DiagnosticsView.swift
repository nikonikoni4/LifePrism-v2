import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var logs: DiagnosticsLog
    @State private var copiedNotice = false

    init(store: AppStore) {
        self.store = store
        self.logs = store.logs
    }

    var body: some View {
        List {
            Section("节点信息") {
                LabeledContent("Instance ID", value: store.instanceId)
                LabeledContent("sync_seq", value: "\(store.currentSyncSeq)")
                LabeledContent("已注册同步表", value: "\(store.registeredSyncTableCount)")
                if let cred = store.pairedCredential {
                    LabeledContent("Host", value: cred.hostInstanceId)
                    LabeledContent("URL", value: cred.baseUrl)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Pinned TLS SHA-256")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(cred.pinnedCertFingerprint)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                } else {
                    LabeledContent("Host", value: "未配对")
                }
            }

            Section("实时诊断日志 (\(logs.entries.count))") {
                if logs.entries.isEmpty {
                    Text("暂无日志")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(Array(logs.entries.reversed())) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.timestamp)
                                .font(.caption2.monospaced())
                                .foregroundColor(.secondary)
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .navigationTitle("服务与诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("清空") {
                    logs.clear()
                }
                Button(copiedNotice ? "已复制" : "复制全部") {
                    UIPasteboard.general.string = logs.exportText()
                    copiedNotice = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        copiedNotice = false
                    }
                }
            }
        }
    }
}
