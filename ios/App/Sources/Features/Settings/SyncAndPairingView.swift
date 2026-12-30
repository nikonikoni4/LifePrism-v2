import DiaryContext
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
    @State private var presentedConflict: DiaryConflictReview?
    @State private var showAdvanced = false

    // Collapsed fallback / advanced fields
    @State private var manualURLOverride = ""
    @State private var hostURL = ""
    @State private var certFingerprint = ""
    @State private var pairCode = ""
    @State private var expectedHostInstanceId: String?
    @State private var deviceName = ""
    @State private var fallbackNotice: String?
    @State private var fallbackIsError = false

    private var palette: LifePrismPalette { store.palette }
    private var hasPairedHost: Bool { store.pairedCredential != nil }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                if let warning = store.keychainWarning {
                    keychainWarningCard(warning)
                }
                if let error = store.lastErrorBanner {
                    errorNoticeCard(error)
                }

                // Fixed module order (conflicts never jump to top inside Settings)
                deviceSection
                settingsSection(title: "对象存储") {
                    ObjectStorageSection(store: store).padding(16)
                }
                connectionSection
                syncSection
                conflictSection
                modelImportSection
                advancedSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 30)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.base.ignoresSafeArea())
        .navigationTitle("配对与同步")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            deviceName = store.localDeviceName.isEmpty ? UIDevice.current.name : store.localDeviceName
            Task {
                await store.refreshNodeCounters()
                if !store.localDeviceName.isEmpty {
                    deviceName = store.localDeviceName
                }
                await store.probeHostSilentlyIfPaired()
            }
        }
        .sheet(isPresented: $showingQRScanner) {
            QRScannerSheet(
                onScanned: { code in
                    showingQRScanner = false
                    dismissKeyboard()
                    Task {
                        let ok = await store.pairFromQRPayload(code, deviceDisplayName: deviceName)
                        if !ok { fillFallbackFieldsSilently(from: code) }
                    }
                },
                onCancel: { showingQRScanner = false }
            )
        }
        .sheet(item: $presentedConflict) { review in
            SyncConflictResolutionSheet(
                review: review,
                store: store,
                palette: palette,
                onClose: { presentedConflict = nil }
            )
        }
        .sheet(isPresented: $reviewingModels) { ProviderImportView(store: store) }
        .alert("确认解除本地配对？", isPresented: $showingUnpairConfirm) {
            Button("解除配对", role: .destructive) { Task { await store.unpairAsync() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("解除后会清除本机保存的同步凭据。重新使用时，需要在电脑端重新生成二维码并扫码。")
        }
    }

    // MARK: - 0. 本机设备信息

    private var trimmedDeviceName: String {
        deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var deviceNameDirty: Bool {
        !trimmedDeviceName.isEmpty
            && trimmedDeviceName.unicodeScalars.count <= DeviceNamePolicy.maxLength
            && !utf8Equal(trimmedDeviceName, store.localDeviceName)
    }

    private var deviceSection: some View {
        settingsSection(title: "本机设备信息") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    TextField("本机名称", text: $deviceName)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundStyle(palette.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(palette.base)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                                        .stroke(palette.line, lineWidth: 0.8)
                                )
                        )

                    Button {
                        dismissKeyboard()
                        Task {
                            if await store.renameLocalDevice(deviceName) {
                                deviceName = store.localDeviceName
                            }
                        }
                    } label: {
                        Text("保存")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(deviceNameDirty ? palette.onBrand : palette.mute)
                            .padding(.horizontal, 16)
                            .frame(height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(deviceNameDirty ? palette.brand : palette.line)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!deviceNameDirty || store.isSyncing)
                }

                Text("实例标识 \(store.instanceId) · 修改名称不影响配对与同步进度")
                    .font(.caption2)
                    .foregroundStyle(palette.mute)
                    .lineLimit(2)
            }
            .padding(16)
        }
    }

    // MARK: - 1. 同步连接配置（无重复状态点，仅呈现配对关系与维护操作）

    private var connectionSection: some View {
        settingsSection(title: "同步连接配置") {
            if let credential = store.pairedCredential {
                HStack(spacing: 12) {
                    iconBadge("desktopcomputer", tint: palette.brand, background: palette.soft)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.pairedHostDisplayName)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text(credential.hostInstanceId)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.mute)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text("已配对")
                        .font(.subheadline)
                        .foregroundStyle(palette.mute)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)

                Divider().padding(.leading, 60)
                actionRow(title: "重新扫码配对", symbol: "qrcode.viewfinder", tint: palette.brand) {
                    store.lastErrorBanner = nil
                    showingQRScanner = true
                }
                .disabled(store.isPairing || store.isSyncing)

                Divider().padding(.leading, 60)
                actionRow(
                    title: "解除配对",
                    symbol: "link.badge.minus",
                    tint: palette.danger,
                    titleColor: palette.danger
                ) {
                    showingUnpairConfirm = true
                }
                .disabled(store.isSyncing)
            } else {
                HStack(spacing: 12) {
                    iconBadge("qrcode.viewfinder", tint: palette.brand, background: palette.soft)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("尚未连接电脑")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text("扫描电脑端二维码完成配对")
                            .font(.caption)
                            .foregroundStyle(palette.mute)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

                Button {
                    store.lastErrorBanner = nil
                    showingQRScanner = true
                } label: {
                    HStack(spacing: 8) {
                        if store.isPairing { ProgressView().tint(palette.onBrand) }
                        Text(store.isPairing ? "正在配对…" : "扫码配对")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.onBrand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.brand))
                }
                .buttonStyle(.plain)
                .disabled(store.isPairing)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: - 2. 同步（唯一实时连接状态源 + 主按钮与测试行充足间距）

    private var syncSection: some View {
        settingsSection(title: "同步") {
            if !hasPairedHost {
                emptyRow("配对电脑后即可同步", symbol: "info.circle")
            } else {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 8, height: 8)
                    Text(statusTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(statusTextColor)
                    Spacer(minLength: 8)
                    if let lastAt = store.lastSyncAt {
                        Text("上次同步 \(Self.compactSyncTime(lastAt))")
                            .font(.caption)
                            .foregroundStyle(palette.mute)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 4)

                VStack(spacing: 12) {
                    Button {
                        dismissKeyboard()
                        Task { await store.runSync(overrideBaseURL: manualURLOverride) }
                    } label: {
                        HStack(spacing: 8) {
                            if store.isSyncing { ProgressView().tint(palette.onBrand) }
                            Text(store.isSyncing ? "正在同步…" : "立即同步")
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.brand))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isSyncing || store.isTestingConnection)

                    if store.isSyncing {
                        Button(role: .destructive) {
                            store.cancelActiveSync()
                        } label: {
                            Text("取消同步")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(palette.danger)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(palette.danger.opacity(0.1))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 22)

                if let errorDetail = connectionFailureDetail {
                    Text(errorDetail)
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(palette.danger.opacity(0.1))
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)
                }

                Divider().padding(.leading, 60)
                actionRow(
                    title: store.connectionState.isUnreachable ? "重新连接" : "测试连接",
                    symbol: store.connectionState.isUnreachable
                        ? "arrow.clockwise"
                        : "antenna.radiowaves.left.and.right",
                    tint: palette.brand,
                    verticalPadding: 16
                ) {
                    dismissKeyboard()
                    Task { await store.testHostConnection(overrideBaseURL: manualURLOverride) }
                }
                .disabled(store.isTestingConnection || store.isSyncing)

                if let summary = store.lastSyncSummary {
                    Text(Self.syncSummaryText(summary))
                        .font(.caption)
                        .foregroundStyle(summary.isComplete ? palette.mute : palette.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                }
            }
        }
    }

    // MARK: - 3. 冲突处理（固定位置，不置顶）

    private var conflictSection: some View {
        let count = store.syncConflictReviews.count
        return settingsSection(
            title: "冲突处理",
            badgeText: count > 0 ? "\(count) 条" : nil,
            highlighted: count > 0
        ) {
            if store.syncConflictReviews.isEmpty {
                emptyRow("暂无待处理冲突", symbol: "checkmark.circle", tint: palette.success)
            } else {
                VStack(spacing: 0) {
                    ForEach(store.syncConflictReviews) { review in
                        Button { presentedConflict = review } label: {
                            HStack(spacing: 12) {
                                iconBadge(
                                    "exclamationmark.triangle.fill",
                                    tint: palette.warning,
                                    background: palette.warning.opacity(0.14)
                                )
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(review.conflict.diaryDate) 日记")
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(palette.ink)
                                    Text(conflictSubtitle(for: review))
                                        .font(.caption)
                                        .foregroundStyle(palette.mute)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.mute.opacity(0.7))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if review.id != store.syncConflictReviews.last?.id {
                            Divider().padding(.leading, 60)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 4. 导入模型配置

    private var modelImportSection: some View {
        settingsSection(title: "导入模型配置") {
            Button { reviewingModels = true } label: {
                HStack(spacing: 12) {
                    iconBadge(
                        "square.and.arrow.down",
                        tint: hasPairedHost ? palette.brand : palette.mute,
                        background: hasPairedHost ? palette.soft : palette.base
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("从电脑导入模型配置")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(hasPairedHost ? palette.ink : palette.mute)
                        if !hasPairedHost {
                            Text("配对电脑后可用")
                                .font(.caption)
                                .foregroundStyle(palette.mute)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.mute.opacity(hasPairedHost ? 0.7 : 0.35))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasPairedHost)
        }
    }

    // MARK: - 5. 折叠高级区（默认隐藏底层地址与备用手动配对）

    private var advancedSection: some View {
        DisclosureGroup("高级", isExpanded: $showAdvanced) {
            if hasPairedHost {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("临时局域网地址")
                            .font(.caption)
                            .foregroundStyle(palette.mute)
                        fallbackField("https://192.168.x.x:64306", text: $manualURLOverride, keyboard: .URL)
                    }

                    HStack {
                        Text("已发现 \(store.discoveredHosts.count) 台电脑")
                            .font(.caption)
                            .foregroundStyle(palette.mute)
                        Spacer()
                        Button("重新扫描") {
                            store.restartBonjourDiscovery(clearResolved: true)
                            store.showToast("已重新扫描局域网")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.brand)
                    }

                    if let url = store.pairedCredential?.baseUrl {
                        Text(url)
                            .font(.caption2.monospaced())
                            .foregroundStyle(palette.mute)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 12)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        if let raw = UIPasteboard.general.string {
                            dismissKeyboard()
                            Task {
                                let ok = await store.pairFromQRPayload(raw, deviceDisplayName: deviceName)
                                if !ok { fillFallbackFieldsSilently(from: raw) }
                            }
                        } else {
                            fallbackIsError = true
                            fallbackNotice = "剪贴板为空"
                        }
                    } label: {
                        Text("从剪贴板粘贴配对信息")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.brand)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(palette.soft))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isPairing)

                    if !store.discoveredHosts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("局域网设备")
                                .font(.caption)
                                .foregroundStyle(palette.mute)
                            ForEach(store.discoveredHosts) { host in
                                Button {
                                    hostURL = host.baseURLString
                                    expectedHostInstanceId = host.hostInstanceId
                                    fallbackIsError = false
                                    fallbackNotice = "已填入 \(host.baseURLString)"
                                } label: {
                                    HStack {
                                        Text(host.baseURLString)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(palette.ink)
                                        Spacer()
                                        Image(systemName: "arrow.down.circle")
                                            .foregroundStyle(palette.brand)
                                    }
                                    .padding(10)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.base))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if let notice = fallbackNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(fallbackIsError ? palette.danger : palette.mute)
                    }

                    VStack(spacing: 8) {
                        fallbackField("https://192.168.x.x:64306", text: $hostURL, keyboard: .URL)
                        fallbackField("TLS 证书 SHA-256 指纹", text: $certFingerprint, keyboard: .asciiCapable)
                        fallbackField("一次性配对码", text: $pairCode, keyboard: .asciiCapable)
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
                        .foregroundStyle(palette.onBrand)
                        .frame(height: 44)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(palette.brand))
                    }
                    .buttonStyle(.plain)
                    .disabled(hostURL.isEmpty || certFingerprint.isEmpty || pairCode.isEmpty || store.isPairing)
                }
                .padding(.top, 12)
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(palette.mute)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.card)
                .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
        )
    }

    // MARK: - Helpers & Subviews

    private var statusDotColor: Color {
        if store.isSyncing { return palette.warning }
        switch store.connectionState {
        case .idle: return palette.brand
        case .checking: return palette.warning
        case .connected: return palette.success
        case .unreachable, .credentialInvalid: return palette.danger
        }
    }

    private var statusTextColor: Color {
        if store.isSyncing { return palette.warning }
        switch store.connectionState {
        case .idle: return palette.ink
        case .checking: return palette.warning
        case .connected: return palette.success
        case .unreachable, .credentialInvalid: return palette.danger
        }
    }

    private var statusTitle: String {
        if store.isSyncing { return "正在同步…" }
        switch store.connectionState {
        case .idle: return "已配对"
        case .checking(let reconnecting): return reconnecting ? "正在重新连接…" : "正在测试连接…"
        case .connected: return "连接正常"
        case .unreachable: return "无法连接电脑"
        case .credentialInvalid: return "凭据已失效"
        }
    }

    private var connectionFailureDetail: String? {
        guard !store.isSyncing else { return nil }
        switch store.connectionState {
        case .unreachable(let detail, _), .credentialInvalid(let detail, _):
            return detail
        default:
            return nil
        }
    }

    private func conflictSubtitle(for review: DiaryConflictReview) -> String {
        switch review.currentSnapshot.state {
        case .deleted: return "当前日记已删除"
        case .absent: return "当前暂无日记"
        case .active: return "电脑与手机都有修改"
        }
    }

    private func settingsSection<Content: View>(
        title: String,
        badgeText: String? = nil,
        highlighted: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.mute)
                Spacer()
                if let badgeText {
                    Text(badgeText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.danger))
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0, content: content)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(palette.card)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(highlighted ? palette.danger.opacity(0.35) : .clear, lineWidth: 1)
                        )
                        .shadow(color: palette.cardShadow, radius: 8, x: 0, y: 2)
                )
        }
    }

    private func iconBadge(_ symbol: String, tint: Color, background: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(background)
                .frame(width: 32, height: 32)
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(tint)
        }
    }

    private func actionRow(
        title: String,
        symbol: String,
        tint: Color,
        titleColor: Color? = nil,
        verticalPadding: CGFloat = 14,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                iconBadge(symbol, tint: tint, background: tint == palette.danger ? palette.danger.opacity(0.1) : palette.soft)
                Text(title)
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(titleColor ?? palette.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.mute.opacity(0.7))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, verticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyRow(_ title: String, symbol: String, tint: Color? = nil) -> some View {
        HStack(spacing: 12) {
            iconBadge(symbol, tint: tint ?? palette.mute, background: (tint ?? palette.mute).opacity(0.12))
            Text(title)
                .font(.subheadline)
                .foregroundStyle(palette.mute)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func fallbackField(_ placeholder: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(keyboard)
            .font(.caption.monospaced())
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.base))
    }

    private func keychainWarningCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.warning)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("清除本地凭据", role: .destructive) {
                Task { await store.unpairAsync() }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(palette.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(palette.danger.opacity(0.35), lineWidth: 1)
                    )
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.warning.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(palette.warning.opacity(0.3), lineWidth: 1)
                )
        )
    }

    private func errorNoticeCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(palette.danger)
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.danger)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                store.lastErrorBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.mute)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.danger.opacity(0.1)))
    }

    private func fillFallbackFieldsSilently(from raw: String) {
        guard let parsed = try? PairingQRPayload.parse(from: raw) else { return }
        if let url = parsed.url, !url.isEmpty { hostURL = url }
        if let fp = parsed.certFingerprint, !fp.isEmpty { certFingerprint = fp }
        if let hid = parsed.hostInstanceId, !hid.isEmpty { expectedHostInstanceId = hid }
        pairCode = parsed.pairCode
    }

    private static func compactSyncTime(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return "刚刚" }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    private static func syncSummaryText(_ summary: SyncSummary) -> String {
        if !summary.converged {
            return "已保存部分进度，请再次同步"
        }
        var parts = ["拉取 \(summary.pulledRows) 条", "推送 \(summary.pushedRows) 条"]
        if summary.blobsSkippedMissing > 0 {
            parts.append("\(summary.blobsSkippedMissing) 个文件待补齐")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Conflict Resolution Sheet (v6: First-mismatch diff preview + Expand + Strict OCC)

private enum ConflictSideChoice: Hashable {
    case current
    case conflict
}

private struct SyncConflictResolutionSheet: View {
    @ObservedObject var store: AppStore
    let palette: LifePrismPalette
    let onClose: () -> Void

    @State private var activeReview: DiaryConflictReview
    @State private var selectedSide: ConflictSideChoice? = nil
    @State private var expandedSides: Set<ConflictSideChoice> = []
    @State private var showingMergeSheet = false
    @State private var occAlertMessage: String? = nil
    @State private var localError: String? = nil
    @State private var isSaving = false

    init(review: DiaryConflictReview, store: AppStore, palette: LifePrismPalette, onClose: @escaping () -> Void) {
        self._activeReview = State(initialValue: review)
        self.store = store
        self.palette = palette
        self.onClose = onClose
    }

    private var diffPreview: DiaryConflictDiffPreview {
        buildDiaryConflictDiffPreview(review: activeReview)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let occMsg = occAlertMessage {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(palette.danger)
                                Text(occMsg)
                                    .font(.subheadline)
                                    .foregroundStyle(palette.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Button("刷新") {
                                Task { await reloadLatestReview() }
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.danger)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(palette.card)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(palette.danger.opacity(0.35), lineWidth: 1)
                                    )
                            )
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(palette.danger.opacity(0.1))
                        )
                    }

                    if let localError {
                        Text(localError)
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.danger.opacity(0.1))
                            )
                    }

                    Text(diffPreview.caption)
                        .font(.subheadline)
                        .foregroundStyle(diffPreview.kind == .currentDeleted ? palette.warning : palette.mute)
                        .padding(.horizontal, 4)

                    versionCard(
                        sideKey: .current,
                        title: platformLabel(for: activeReview.current?.updatedBy, fallback: "当前版本"),
                        roleTag: "当前版本",
                        isPrimaryRole: true,
                        timestamp: activeReview.current.map { DateFormatters.localDateTimeString(fromUtcIso: $0.updatedAt) }
                            ?? activeReview.currentSnapshot.deletedAt.map { DateFormatters.localDateTimeString(fromUtcIso: $0) },
                        sideData: diffPreview.currentSide,
                        missingText: activeReview.currentSnapshot.state == .deleted ? "此日记已删除" : "当前暂无日记"
                    )

                    versionCard(
                        sideKey: .conflict,
                        title: platformLabel(for: activeReview.conflict.sourceDevice, fallback: "冲突副本"),
                        roleTag: "冲突副本",
                        isPrimaryRole: false,
                        timestamp: DateFormatters.localDateTimeString(fromUtcIso: activeReview.conflict.sourceUpdatedAt),
                        sideData: diffPreview.conflictSide,
                        missingText: nil
                    )

                    VStack(spacing: 12) {
                        Button {
                            showingMergeSheet = true
                        } label: {
                            Text("编辑合并后保存")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(palette.brand)
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(palette.soft))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving)

                        Button {
                            guard let choice = selectedChoice else { return }
                            Task { await submit(choice: choice) }
                        } label: {
                            HStack(spacing: 8) {
                                if isSaving { ProgressView().tint(palette.onBrand) }
                                Text(primarySaveTitle)
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(selectedSide == nil ? palette.mute : palette.onBrand)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(selectedSide == nil ? palette.line : palette.brand)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedSide == nil || isSaving)
                    }
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .background(palette.base.ignoresSafeArea())
            .navigationTitle(activeReview.conflict.diaryDate)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回", action: onClose).disabled(isSaving)
                }
            }
            .sheet(isPresented: $showingMergeSheet) {
                MergeConflictContentSheet(
                    initialText: initialMergeText,
                    palette: palette,
                    onCancel: { showingMergeSheet = false },
                    onSave: { merged in
                        showingMergeSheet = false
                        Task { await submit(choice: .merge(contentMd: merged)) }
                    }
                )
            }
        }
    }

    private var initialMergeText: String {
        if let cur = activeReview.current?.contentMd, !cur.isEmpty {
            return "\(cur)\n\n\(activeReview.conflict.contentMd)"
        }
        return activeReview.conflict.contentMd
    }

    private var selectedChoice: DiaryConflictResolutionChoice? {
        switch selectedSide {
        case .current: return .keepCurrent
        case .conflict: return .keepConflict
        case nil: return nil
        }
    }

    private var primarySaveTitle: String {
        guard let selectedSide else { return "请先选择要保留的版本" }
        switch selectedSide {
        case .current:
            if activeReview.currentSnapshot.state == .deleted {
                return "保持已删除"
            }
            let label = platformLabel(for: activeReview.current?.updatedBy, fallback: "当前版本")
            return "保留\(label)"
        case .conflict:
            let label = platformLabel(for: activeReview.conflict.sourceDevice, fallback: "冲突副本")
            return "保留\(label)"
        }
    }

    private func versionCard(
        sideKey: ConflictSideChoice,
        title: String,
        roleTag: String,
        isPrimaryRole: Bool,
        timestamp: String?,
        sideData: DiaryDiffPreviewSide?,
        missingText: String?
    ) -> some View {
        let isSelected = selectedSide == sideKey
        let isExpanded = expandedSides.contains(sideKey)

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                selectedSide = sideKey
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 19))
                            .foregroundStyle(isSelected ? palette.brand : palette.mute.opacity(0.65))
                        Text(title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text(roleTag)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(isPrimaryRole ? palette.brand : palette.mute)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(isPrimaryRole ? palette.soft : palette.base))
                        Spacer(minLength: 4)
                        if let timestamp {
                            Text(timestamp)
                                .font(.caption2)
                                .foregroundStyle(palette.mute)
                        }
                    }

                    diffContentBox(sideData: sideData, isExpanded: isExpanded, missingText: missingText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let sideData, sideData.isTruncated {
                HStack {
                    Spacer()
                    Button(isExpanded ? "收起" : "展开全文") {
                        if isExpanded {
                            expandedSides.remove(sideKey)
                        } else {
                            expandedSides.insert(sideKey)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.brand)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isSelected ? palette.soft.opacity(0.45) : palette.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(isSelected ? palette.brand : palette.line, lineWidth: isSelected ? 1.6 : 0.9)
                )
        )
    }

    @ViewBuilder
    private func diffContentBox(
        sideData: DiaryDiffPreviewSide?,
        isExpanded: Bool,
        missingText: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let sideData {
                if !isExpanded, let prefixNote = sideData.prefixNote {
                    Text("… \(prefixNote)")
                        .font(.caption2)
                        .foregroundStyle(palette.mute)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.line.opacity(0.45))
                }

                let rows = isExpanded ? sideData.fullLines : sideData.previewLines
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(line.lineNumber)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.mute.opacity(0.75))
                                .frame(width: 24, alignment: .trailing)
                            Group {
                                if line.text.isEmpty {
                                    Text("(空行)")
                                        .italic()
                                        .font(.caption)
                                        .foregroundStyle(palette.mute)
                                } else {
                                    Text(line.text)
                                        .font(.system(size: 14.5, design: .serif))
                                        .foregroundStyle(palette.ink)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(line.isMismatch ? palette.warning.opacity(0.14) : Color.clear)
                        .overlay(
                            Rectangle()
                                .fill(line.isMismatch ? palette.warning : Color.clear)
                                .frame(width: 3),
                            alignment: .leading
                        )
                    }
                }
                .padding(.vertical, 6)
                .textSelection(.enabled)

                if !isExpanded, let suffixNote = sideData.suffixNote {
                    Text("… \(suffixNote)")
                        .font(.caption2)
                        .foregroundStyle(palette.mute)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(palette.line.opacity(0.45))
                }
            } else {
                Text(missingText ?? "暂无正文")
                    .italic()
                    .font(.subheadline)
                    .foregroundStyle(palette.mute)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.base.opacity(0.9))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.line, lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func platformLabel(for source: String?, fallback: String) -> String {
        store.resolveDeviceLabel(for: source, fallback: fallback)
    }

    private func submit(choice: DiaryConflictResolutionChoice) async {
        isSaving = true
        occAlertMessage = nil
        localError = nil
        let outcome = await store.resolveSyncConflict(review: activeReview, choice: choice)
        isSaving = false
        switch outcome {
        case .resolved:
            onClose()
        case .stale:
            occAlertMessage = "这篇日记刚刚被更新，请刷新后再保存。"
        case .failed(let message):
            localError = message
        }
    }

    private func reloadLatestReview() async {
        await store.refreshNodeCounters()
        if let fresh = store.syncConflictReviews.first(where: { $0.id == activeReview.id }) {
            activeReview = fresh
            selectedSide = nil
            expandedSides.removeAll()
            occAlertMessage = nil
            localError = nil
        } else {
            onClose()
        }
    }
}

private struct MergeConflictContentSheet: View {
    @State private var text: String
    @State private var showEmptyError = false
    let palette: LifePrismPalette
    let onCancel: () -> Void
    let onSave: (String) -> Void

    init(
        initialText: String,
        palette: LifePrismPalette,
        onCancel: @escaping () -> Void,
        onSave: @escaping (String) -> Void
    ) {
        self._text = State(initialValue: initialText)
        self.palette = palette
        self.onCancel = onCancel
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $text)
                    .font(.system(size: 15.5, design: .serif))
                    .foregroundStyle(palette.ink)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.card)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(palette.line, lineWidth: 0.8)
                            )
                    )
                    .frame(maxHeight: .infinity)

                if showEmptyError {
                    Text("合并内容不能为空")
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }

                Button {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        showEmptyError = true
                    } else {
                        showEmptyError = false
                        onSave(text)
                    }
                } label: {
                    Text("保存")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.onBrand)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.brand))
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .background(palette.base.ignoresSafeArea())
            .navigationTitle("编辑合并内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}
