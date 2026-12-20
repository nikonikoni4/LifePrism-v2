import LifePrismAdapters
import LifePrismShared
import SwiftUI
import SyncContext
import UIKit

struct SyncAndPairingView: View {
    @ObservedObject var store: AppStore

    @State private var manualURLOverride: String = ""
    @State private var hostURL: String = ""
    @State private var certFingerprint: String = ""
    @State private var pairCode: String = ""
    @State private var expectedHostInstanceId: String?
    @State private var deviceName: String = ""
    @State private var pasteNotice: String?
    @State private var pasteIsError: Bool = false
    @State private var showingQRScanner = false

    var body: some View {
        Form {
            if let warning = store.keychainWarning {
                Section("凭据警告") {
                    Text(warning)
                        .font(.caption)
                        .foregroundColor(.orange)
                    Button("清除本地 Keychain 凭据", role: .destructive) {
                        Task { await store.unpairAsync() }
                    }
                }
            }

            if let banner = store.lastErrorBanner {
                Section("最近错误") {
                    Text(banner)
                        .font(.caption.monospaced())
                        .foregroundColor(.red)
                }
            }

            // MARK: - Bidirectional Sync Control
            Section("局域网双向同步") {
                if let cred = store.pairedCredential {
                    LabeledContent("Host ID", value: cred.hostInstanceId)
                    LabeledContent("局域网地址", value: cred.baseUrl)
                    LabeledContent("本机设备名", value: cred.displayName)
                    LabeledContent("固定 TLS 指纹", value: "\(cred.pinnedCertFingerprint.prefix(18))…")

                    TextField("临时覆盖地址（可选 https://IP:Port）", text: $manualURLOverride)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    Button {
                        Task {
                            await store.runSync(overrideBaseURL: manualURLOverride)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if store.isSyncing {
                                ProgressView().padding(.trailing, 8)
                                Text("正在双向同步 16 张表与媒体…")
                            } else {
                                Label("立即双向同步", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(store.isSyncing)

                    if store.isSyncing {
                        Button("取消当前同步", role: .destructive) {
                            store.cancelActiveSync()
                        }
                    }

                    Button("解除本地配对", role: .destructive) {
                        Task { await store.unpairAsync() }
                    }
                    Text("提示：解除本地配对后，若需重新配对同一台 Windows，请先在 Windows 端吊销旧设备记录。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("尚未配对 Windows 宿主。请使用下方扫码、粘贴 JSON 或局域网发现完成配对。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            if let summary = store.lastSyncSummary {
                Section("上次同步结果") {
                    LabeledContent("收敛状态", value: Self.convergenceLabel(summary))
                    LabeledContent("同步轮次", value: "\(summary.rounds)")
                    LabeledContent("拉取页数 / 推送页数", value: "\(summary.pullPages) / \(summary.pushPages)")
                    LabeledContent("拉取行数 / 本地变更", value: "\(summary.pulledRows) / \(summary.localMutated)")
                    LabeledContent("推送行数 / 远端变更", value: "\(summary.pushedRows) / \(summary.remoteMutated)")
                    LabeledContent("下载二进制", value: "\(summary.blobsDownloaded) 个 (\(summary.bytesDownloaded) B)")
                    LabeledContent("上传二进制", value: "\(summary.blobsUploaded) 个 (\(summary.bytesUploaded) B)")
                    if summary.blobsSkippedMissing > 0 {
                        LabeledContent("待对端补齐", value: "\(summary.blobsSkippedMissing) 个 (404)")
                    }
                }
            }

            // MARK: - Bonjour Discovery
            Section("局域网发现 (mDNS / Bonjour)") {
                if store.discoveredHosts.isEmpty {
                    HStack {
                        ProgressView().padding(.trailing, 6)
                        Text("正在扫描同局域网内的 Windows 宿主…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else {
                    ForEach(store.discoveredHosts) { host in
                        Button {
                            // Security: Bonjour fills LAN URL only; TLS fingerprint MUST come from trusted QR/JSON.
                            hostURL = host.baseURLString
                            expectedHostInstanceId = host.hostInstanceId
                            pasteIsError = false
                            pasteNotice = "已填入局域网地址 \(host.baseURLString)。请扫描 Windows 二维码或粘贴配对 JSON 填入可信指纹与配对码。"
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(host.hostInstanceId)
                                        .font(.headline)
                                    if host.protocolVersion != SyncProtocolConstants.protocolVersion {
                                        Text("协议 v\(host.protocolVersion) 不兼容")
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    }
                                }
                                Text(host.baseURLString)
                                    .font(.caption.monospaced())
                                Text("广播指纹参考：\(host.certFingerprint.prefix(16))…")
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
                Button("重新扫描局域网") {
                    store.startBonjourDiscovery()
                }
            }

            // MARK: - Pairing Form
            Section("快捷配对（可信来源）") {
                Button {
                    showingQRScanner = true
                } label: {
                    Label("扫描 Windows 配对二维码", systemImage: "qrcode.viewfinder")
                }

                Button {
                    if let raw = UIPasteboard.general.string {
                        applyPastedPayload(raw)
                    } else {
                        pasteIsError = true
                        pasteNotice = "剪贴板为空"
                    }
                } label: {
                    Label("从剪贴板粘贴配对 JSON", systemImage: "doc.on.clipboard")
                }

                if let notice = pasteNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundColor(pasteIsError ? .orange : .secondary)
                }
            }

            Section("配对参数") {
                TextField("Windows HTTPS 地址 (https://IP:Port)", text: $hostURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("可信 TLS 证书 SHA-256 指纹 (64位十六进制)", text: $certFingerprint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.monospaced())
                TextField("一次性配对码 (pair_code)", text: $pairCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.caption.monospaced())
                TextField("本机名称", text: $deviceName)

                if let expected = expectedHostInstanceId, !expected.isEmpty {
                    LabeledContent("预期宿主 ID", value: expected)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Button {
                    Task {
                        await store.pairWithHost(
                            baseURLString: hostURL,
                            certFingerprint: certFingerprint,
                            pairCode: pairCode,
                            deviceDisplayName: deviceName,
                            expectedHostInstanceId: expectedHostInstanceId
                        )
                    }
                } label: {
                    HStack {
                        Spacer()
                        if store.isPairing {
                            ProgressView().padding(.trailing, 8)
                            Text("正在验证 TLS 指纹并配对…")
                        } else {
                            Text("发起配对")
                                .font(.headline)
                        }
                        Spacer()
                    }
                }
                .disabled(hostURL.isEmpty || certFingerprint.isEmpty || pairCode.isEmpty || store.isPairing)
            }
        }
        .navigationTitle("配对与同步")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if deviceName.isEmpty {
                deviceName = UIDevice.current.name
            }
        }
        .sheet(isPresented: $showingQRScanner) {
            QRScannerSheet(
                onScanned: { code in
                    showingQRScanner = false
                    applyPastedPayload(code)
                },
                onCancel: {
                    showingQRScanner = false
                }
            )
        }
    }

    private func applyPastedPayload(_ raw: String) {
        do {
            let parsed = try PairingQRPayload.parse(from: raw)
            if let url = parsed.url, !url.isEmpty {
                hostURL = url
            }
            if let fp = parsed.certFingerprint, !fp.isEmpty {
                certFingerprint = fp
            }
            if let hid = parsed.hostInstanceId, !hid.isEmpty {
                expectedHostInstanceId = hid
            }
            pairCode = parsed.pairCode
            pasteIsError = false
            pasteNotice = "已从配对载荷填入参数。"
        } catch {
            pasteIsError = true
            pasteNotice = error.localizedDescription
        }
    }

    private static func convergenceLabel(_ summary: SyncSummary) -> String {
        if !summary.converged {
            switch summary.stopReason {
            case .pullPageLimit, .pushPageLimit:
                return "已分批保存进度，请再次点击同步"
            case .roundLimit, .converged:
                return "未完全收敛"
            }
        }
        if summary.blobsSkippedMissing > 0 {
            return "元数据已收敛，\(summary.blobsSkippedMissing) 个文件待补齐"
        }
        return "已完全收敛"
    }
}
