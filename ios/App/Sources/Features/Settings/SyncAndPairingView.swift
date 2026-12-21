import LifePrismAdapters
import LifePrismShared
import SwiftUI
import SyncContext
import UIKit

struct SyncAndPairingView: View {
    @ObservedObject var store: AppStore

    @State private var showingQRScanner = false
    @State private var reviewingModels = false
    @State private var showingUnpairConfirm = false
    @State private var showManualFallback = false
    @State private var showAdvancedOptions = false

    // Fallback / advanced states (hidden by default)
    @State private var manualURLOverride: String = ""
    @State private var hostURL: String = ""
    @State private var certFingerprint: String = ""
    @State private var pairCode: String = ""
    @State private var expectedHostInstanceId: String?
    @State private var deviceName: String = ""
    @State private var fallbackNotice: String?
    @State private var fallbackIsError: Bool = false

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                if let warning = store.keychainWarning {
                    warningCard(warning)
                }

                if let banner = store.lastErrorBanner {
                    errorCard(banner)
                }

                if let cred = store.pairedCredential {
                    pairedHostCard(cred)
                    Button {
                        reviewingModels = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "square.and.arrow.down").foregroundColor(palette.brand)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("查看待导入的模型配置").font(.headline).foregroundColor(palette.ink)
                                Text("需在电脑单独授权，日常同步不传输密钥")
                                    .font(.caption).foregroundColor(palette.mute)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundColor(palette.mute)
                        }.padding(18).background(cardBackground)
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: $reviewingModels) { ProviderImportView(store: store) }

                    if let summary = store.lastSyncSummary {
                        lastSyncCard(summary)
                    }

                    pairedActionsCard
                    advancedPairedDisclosure
                } else {
                    unpairedHeroCard
                    manualFallbackDisclosure
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.base.ignoresSafeArea())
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
                    dismissKeyboard()
                    Task {
                        let ok = await store.pairFromQRPayload(code, deviceDisplayName: deviceName)
                        if !ok {
                            fillFallbackFieldsSilently(from: code)
                        }
                    }
                },
                onCancel: {
                    showingQRScanner = false
                }
            )
        }
        .alert("确认解除本地配对？", isPresented: $showingUnpairConfirm) {
            Button("解除配对", role: .destructive) {
                Task { await store.unpairAsync() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("解除后将清除本机保存的同步凭据；如需重新配对同一台 Windows，请先在电脑端撤销旧设备。")
        }
    }

    // MARK: - Unpaired: Single-Button QR Hero

    private var unpairedHeroCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(palette.soft)
                    .frame(width: 68, height: 68)
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(palette.brand)
            }
            .padding(.top, 6)

            VStack(spacing: 6) {
                Text("连接 Windows 电脑")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(palette.ink)
                Text("在电脑端打开「设置 → 设备与同步」点击扫码配对，用手机扫描屏幕上的二维码即可一步完成连接。")
                    .font(.system(size: 13.5))
                    .foregroundColor(palette.mute)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }

            Button {
                store.lastErrorBanner = nil
                showingQRScanner = true
            } label: {
                HStack(spacing: 8) {
                    if store.isPairing {
                        ProgressView().tint(palette.onBrand)
                        Text("正在验证并配对…")
                    } else {
                        Image(systemName: "qrcode.viewfinder")
                        Text("扫码配对")
                    }
                }
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(palette.onBrand)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(palette.brand)
                )
            }
            .buttonStyle(.plain)
            .disabled(store.isPairing)

            if !store.discoveredHosts.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                    Text("已发现同局域网电脑 \(store.discoveredHosts.count) 台，可直接扫码")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
    }

    // MARK: - Paired: Status + Sync + Test Connection

    private func pairedHostCard(_ cred: PairedHostCredential) -> some View {
        let dotColor: Color = {
            if let test = store.lastConnectionTest {
                return test.ok ? palette.success : palette.danger
            }
            return palette.brand
        }()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.soft)
                        .frame(width: 44, height: 44)
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(palette.brand)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 8, height: 8)
                        Text("已配对 Windows 电脑")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(palette.ink)
                    }
                    Text("\(cred.hostInstanceId) · \(cred.baseUrl)")
                        .font(.caption.monospaced())
                        .foregroundColor(palette.mute)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }

            if let test = store.lastConnectionTest {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: test.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(test.ok ? palette.success : palette.danger)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(test.summary)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(test.ok ? palette.success : palette.danger)
                        if let detail = test.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundColor(palette.mute)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(11)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill((test.ok ? palette.success : palette.danger).opacity(0.1))
                )
            }

            VStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    Task {
                        await store.runSync(overrideBaseURL: manualURLOverride)
                    }
                } label: {
                    HStack(spacing: 8) {
                        if store.isSyncing {
                            ProgressView().tint(palette.onBrand)
                            Text("正在同步…")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("立即同步")
                        }
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(palette.onBrand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.brand)
                    )
                }
                .buttonStyle(.plain)
                .disabled(store.isSyncing || store.isTestingConnection)

                if store.isSyncing {
                    Button(role: .destructive) {
                        store.cancelActiveSync()
                    } label: {
                        Text("取消同步")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundColor(palette.danger)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(palette.danger.opacity(0.1))
                            )
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        dismissKeyboard()
                        Task {
                            await store.testHostConnection(overrideBaseURL: manualURLOverride)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if store.isTestingConnection {
                                ProgressView()
                                    .scaleEffect(0.85)
                                Text("正在测试连接…")
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                                Text("测试连接")
                            }
                        }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.brand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(palette.soft)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isTestingConnection)
                }
            }
        }
        .padding(18)
        .background(cardBackground)
    }

    private func lastSyncCard(_ summary: SyncSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("上次同步")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(palette.ink)
                Spacer()
                Text(Self.convergenceLabel(summary))
                    .font(.caption.weight(.medium))
                    .foregroundColor(summary.converged ? palette.success : palette.warning)
            }

            HStack(spacing: 14) {
                syncStatPill(label: "拉取", value: "\(summary.pulledRows)")
                syncStatPill(label: "推送", value: "\(summary.pushedRows)")
                syncStatPill(label: "媒体", value: "↓\(summary.blobsDownloaded) ↑\(summary.blobsUploaded)")
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private func syncStatPill(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundColor(palette.mute)
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(palette.ink)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.base)
        )
    }

    private var pairedActionsCard: some View {
        VStack(spacing: 0) {
            Button {
                store.lastErrorBanner = nil
                showingQRScanner = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(palette.brand)
                        .frame(width: 24)
                    Text("重新扫码配对")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.ink)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.mute.opacity(0.6))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isPairing || store.isSyncing)

            Divider().padding(.leading, 52)

            Button {
                showingUnpairConfirm = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "trash")
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundColor(palette.danger)
                        .frame(width: 24)
                    Text("解除配对")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(palette.danger)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isSyncing)
        }
        .background(cardBackground)
    }

    // MARK: - Collapsed Advanced / Fallback Disclosures

    private var advancedPairedDisclosure: some View {
        DisclosureGroup("高级选项", isExpanded: $showAdvancedOptions) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("临时覆盖局域网地址（可选）")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                    TextField("https://192.168.x.x:64306", text: $manualURLOverride)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.subheadline.monospaced())
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.base)
                        )
                }

                HStack {
                    Text("局域网发现：\(store.discoveredHosts.count) 台电脑")
                        .font(.caption)
                        .foregroundColor(palette.mute)
                    Spacer()
                    Button("重新扫描") {
                        store.startBonjourDiscovery()
                    }
                    .font(.caption.weight(.medium))
                    .foregroundColor(palette.brand)
                }
            }
            .padding(.top, 10)
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundColor(palette.mute)
        .padding(16)
        .background(cardBackground)
    }

    private var manualFallbackDisclosure: some View {
        DisclosureGroup("手动配对（备用）", isExpanded: $showManualFallback) {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    if let raw = UIPasteboard.general.string {
                        dismissKeyboard()
                        Task {
                            let ok = await store.pairFromQRPayload(raw, deviceDisplayName: deviceName)
                            if !ok {
                                fillFallbackFieldsSilently(from: raw)
                            }
                        }
                    } else {
                        fallbackIsError = true
                        fallbackNotice = "剪贴板为空"
                    }
                } label: {
                    Label("从剪贴板粘贴配对 JSON 并配对", systemImage: "doc.on.clipboard")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(palette.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(palette.soft)
                        )
                }
                .buttonStyle(.plain)
                .disabled(store.isPairing)

                if !store.discoveredHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("局域网发现（点击填入地址）")
                            .font(.caption)
                            .foregroundColor(palette.mute)
                        ForEach(store.discoveredHosts) { host in
                            Button {
                                hostURL = host.baseURLString
                                expectedHostInstanceId = host.hostInstanceId
                                fallbackIsError = false
                                fallbackNotice = "已填入地址 \(host.baseURLString)"
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.hostInstanceId)
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(palette.ink)
                                        Text(host.baseURLString)
                                            .font(.caption2.monospaced())
                                            .foregroundColor(palette.mute)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.down.circle")
                                        .foregroundColor(palette.brand)
                                }
                                .padding(10)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(palette.base)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let notice = fallbackNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundColor(fallbackIsError ? palette.danger : palette.mute)
                }

                VStack(spacing: 8) {
                    fallbackField("Windows HTTPS 地址 (https://IP:Port)", text: $hostURL, keyboard: .URL)
                    fallbackField("TLS 证书 SHA-256 指纹 (64位)", text: $certFingerprint, keyboard: .asciiCapable)
                    fallbackField("一次性配对码 (pair_code)", text: $pairCode, keyboard: .asciiCapable)
                    fallbackField("本机名称", text: $deviceName, keyboard: .default)
                }

                Button {
                    dismissKeyboard()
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
                            ProgressView().tint(palette.onBrand)
                        } else {
                            Text("发起配对")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        Spacer()
                    }
                    .foregroundColor(palette.onBrand)
                    .frame(height: 42)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.brand)
                    )
                }
                .buttonStyle(.plain)
                .disabled(hostURL.isEmpty || certFingerprint.isEmpty || pairCode.isEmpty || store.isPairing)
            }
            .padding(.top, 12)
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundColor(palette.mute)
        .padding(16)
        .background(cardBackground)
    }

    private func fallbackField(_ placeholder: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(keyboard)
            .font(.caption.monospaced())
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.base)
            )
    }

    // MARK: - Warning & Error Cards

    private func warningCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(palette.warning)
                Text(text)
                    .font(.caption)
                    .foregroundColor(palette.ink)
            }
            Button("清除本地凭据", role: .destructive) {
                Task { await store.unpairAsync() }
            }
            .font(.caption.weight(.semibold))
        }
        .padding(14)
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

    private func errorCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundColor(palette.danger)
                .padding(.top, 1)
            Text(text)
                .font(.caption)
                .foregroundColor(palette.danger)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                store.lastErrorBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(palette.mute)
            }
            .buttonStyle(.plain)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.danger.opacity(0.1))
        )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(palette.card)
            .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
    }

    private func fillFallbackFieldsSilently(from raw: String) {
        guard let parsed = try? PairingQRPayload.parse(from: raw) else { return }
        if let url = parsed.url, !url.isEmpty { hostURL = url }
        if let fp = parsed.certFingerprint, !fp.isEmpty { certFingerprint = fp }
        if let hid = parsed.hostInstanceId, !hid.isEmpty { expectedHostInstanceId = hid }
        pairCode = parsed.pairCode
    }

    private static func convergenceLabel(_ summary: SyncSummary) -> String {
        if !summary.converged {
            switch summary.stopReason {
            case .pullPageLimit, .pushPageLimit:
                return "已分批保存进度，请再次同步"
            case .roundLimit, .converged:
                return "未完全收敛"
            }
        }
        if summary.blobsSkippedMissing > 0 {
            return "元数据已同步，\(summary.blobsSkippedMissing) 个文件待补齐"
        }
        return "已同步"
    }
}
