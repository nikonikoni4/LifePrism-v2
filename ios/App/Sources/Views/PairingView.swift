import LifePrismSyncCore
import SwiftUI
import UIKit

struct PairingView: View {
    @ObservedObject var vm: AppViewModel
    @State private var hostURL: String = ""
    @State private var certFingerprint: String = ""
    @State private var pairCode: String = ""
    @State private var expectedHostInstanceId: String? = nil
    @State private var deviceName: String = ""
    @State private var pasteNotice: String?
    @State private var pasteIsError: Bool = false
    @State private var showingQRScanner = false

    var body: some View {
        NavigationStack {
            Form {
                if let warning = vm.keychainWarning {
                    Section("凭据警告") {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                        Button("清除本地 Keychain 凭据", role: .destructive) {
                            Task { await vm.unpairAsync() }
                        }
                    }
                }

                if let banner = vm.lastErrorBanner {
                    Section("错误") {
                        Text(banner)
                            .font(.caption.monospaced())
                            .foregroundColor(.red)
                    }
                }

                if let cred = vm.pairedCredential {
                    Section("当前已配对") {
                        LabeledContent("Host ID", value: cred.hostInstanceId)
                        LabeledContent("地址", value: cred.baseUrl)
                        LabeledContent("设备名", value: cred.displayName)
                        LabeledContent("Peer ID", value: cred.peerId)
                        LabeledContent("TLS 指纹", value: "\(cred.pinnedCertFingerprint.prefix(20))…")
                        Button("解除本地配对", role: .destructive) {
                            Task { await vm.unpairAsync() }
                        }
                        Text("提示：解除本地配对后，若需重新配对同一台 Windows，请先在 Windows 端吊销旧设备记录。")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    if vm.discoveredHosts.isEmpty {
                        HStack {
                            ProgressView()
                                .padding(.trailing, 6)
                            Text("正在通过 Bonjour 扫描局域网 Windows 宿主…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(vm.discoveredHosts) { host in
                            Button {
                                // Security: Bonjour discovery only fills the LAN URL (unauthenticated network broadcast).
                                // The pinned TLS fingerprint MUST come from a trusted out-of-band source (Windows QR / JSON / manual check).
                                hostURL = host.baseURLString
                                expectedHostInstanceId = host.hostInstanceId
                                pasteIsError = false
                                pasteNotice = "已填入局域网地址 \(host.baseURLString)。为防局域网中间人仿冒，请通过扫描 Windows 二维码或粘贴配对 JSON 填入可信指纹与配对码。"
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
                                    Text("广播指纹参考: \(host.certFingerprint.prefix(16))…（请与 Windows 核对）")
                                        .font(.caption2.monospaced())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                    Button("重新扫描局域网") {
                        vm.startBonjourDiscovery()
                    }
                } header: {
                    Text("局域网发现 (mDNS / Bonjour)")
                }

                Section("快捷填充（可信来源）") {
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
                            await vm.pairWithHost(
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
                            if vm.isPairing {
                                ProgressView().padding(.trailing, 8)
                                Text("正在验证 TLS 指纹并配对…")
                            } else {
                                Text("发起配对")
                                    .font(.headline)
                            }
                            Spacer()
                        }
                    }
                    .disabled(hostURL.isEmpty || certFingerprint.isEmpty || pairCode.isEmpty || vm.isPairing)
                }
            }
            .navigationTitle("设备配对")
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
}
