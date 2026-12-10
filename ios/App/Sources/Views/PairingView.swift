import LifePrismSyncCore
import SwiftUI
import UIKit

struct PairingView: View {
    @ObservedObject var vm: AppViewModel
    @State private var hostURL: String = ""
    @State private var certFingerprint: String = ""
    @State private var pairCode: String = ""
    @State private var deviceName: String = ""
    @State private var pasteError: String?
    @State private var showingQRScanner = false

    var body: some View {
        NavigationStack {
            Form {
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
                            vm.unpair()
                        }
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
                                hostURL = host.baseURLString
                                certFingerprint = host.certFingerprint
                                pasteError = nil
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(host.hostInstanceId)
                                        .font(.headline)
                                    Text(host.baseURLString)
                                        .font(.caption.monospaced())
                                    Text("fp: \(host.certFingerprint.prefix(24))…")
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

                Section("快捷填充") {
                    Button {
                        showingQRScanner = true
                    } label: {
                        Label("扫描 Windows 配对二维码", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        if let raw = UIPasteboard.general.string {
                            applyPastedPayload(raw)
                        } else {
                            pasteError = "剪贴板为空"
                        }
                    } label: {
                        Label("从剪贴板粘贴配对 JSON", systemImage: "doc.on.clipboard")
                    }

                    if let err = pasteError {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                Section("配对参数") {
                    TextField("Windows HTTPS 地址 (https://IP:Port)", text: $hostURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("TLS 证书 SHA-256 指纹 (64位十六进制)", text: $certFingerprint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())
                    TextField("一次性配对码 (pair_code)", text: $pairCode)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.caption.monospaced())
                    TextField("本机名称", text: $deviceName)

                    Button {
                        Task {
                            await vm.pairWithHost(
                                baseURLString: hostURL,
                                certFingerprint: certFingerprint,
                                pairCode: pairCode,
                                deviceDisplayName: deviceName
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
            pairCode = parsed.pairCode
            pasteError = nil
        } catch {
            pasteError = error.localizedDescription
        }
    }
}
