import LifePrismAdapters
import LifePrismShared
import SwiftUI
import SyncContext
import UIKit

struct SyncFrequencyView: View {
    let palette: LifePrismPalette

    var body: some View {
        List {
            Section {
                timing("打开或回到前台", "检查云端更新")
                timing("停止编辑后", "约 8～10 秒")
                timing("进入后台后", "由系统安排")
            } header: {
                Label("iPhone · 云端", systemImage: "iphone")
            } footer: {
                Text("上次自动同步成功后 15 秒内，切回前台会跳过检查。持续使用时不会定时拉取。后台最早 15 分钟后可能刷新。")
            }.listRowBackground(palette.card)

            Section {
                timing("启动后", "约 3 秒")
                timing("空闲时检查更新", "每 10 分钟")
                timing("停止编辑后", "约 20 秒")
                timing("持续编辑时", "最长等 2 分钟")
                timing("仅有电脑活动", "约 15 分钟")
            } header: {
                Label("Windows · 云端", systemImage: "desktopcomputer")
            } footer: {
                Text("两端各自开启云端自动同步后生效。临时网络错误会在约 30 秒、2 分钟、5 分钟、15 分钟后依次重试，之后每次等 15 分钟。")
            }.listRowBackground(palette.card)

            Section {
                Text("局域网需要手动同步。电脑发起时，请让 LifePrism 在手机前台运行。")
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
            } header: {
                Label("局域网", systemImage: "wifi")
            } footer: {
                Text("切到局域网后，Windows 会暂停云端自动同步。iPhone 只切换手动同步方式，云端自动同步仍由「云端」里的开关控制。")
            }
            .listRowBackground(palette.card)
        }
        .settingsPage(palette)
        .navigationTitle("同步频率").navigationBarTitleDisplayMode(.inline)
    }

    private func timing(_ title: String, _ value: String) -> some View {
        SettingsValue(title: title, value: value, color: palette.mute, valueFont: .callout)
            .font(.callout).frame(minHeight: 27).settingsInsets()
    }
}

struct EditDeviceName: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var confirmCancel = false
    @State private var saving = false
    @State private var saveError: String?
    @FocusState private var focused: Bool
    private let initial: String

    init(store: AppStore) {
        self.store = store
        self.initial = store.localDeviceName
        _draft = State(initialValue: store.localDeviceName)
    }

    private var dirty: Bool { !utf8Equal(draft.trimmingCharacters(in: .whitespacesAndNewlines), initial) }
    private var validation: String? {
        do { _ = try DeviceNamePolicy.validate(draft); return nil }
        catch let error as SyncCoreError { return error.detail }
        catch { return "请检查本机名称。" }
    }

    private func save() {
        guard dirty, validation == nil, !saving else { return }
        saving = true
        Task { @MainActor in
            if await store.renameLocalDevice(draft) { dismiss() }
            else { saveError = "未能保存本机名称，请重试。" }
            saving = false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("本机名称", text: $draft).focused($focused)
                            .submitLabel(.done).onSubmit { save() }
                            .accessibilityIdentifier("name.input")
                        if !draft.isEmpty {
                            Button { draft = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                            }.buttonStyle(.borderless).accessibilityLabel("清空名称")
                        }
                    }.frame(minHeight: 44).disabled(saving)
                } footer: {
                    if let error = validation ?? saveError { Text(error).foregroundStyle(store.palette.danger) }
                }.listRowBackground(store.palette.card)
            }
            .settingsPage(store.palette)
            .navigationTitle("本机名称").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { if dirty { confirmCancel = true } else { dismiss() } }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(!dirty || validation != nil || saving)
                }
            }
        }
        .task { focused = true }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(dirty || saving)
        .confirmationDialog("放弃本次修改？", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
    }
}

struct LANConnectionTest: View {
    @ObservedObject var store: AppStore
    let manualURL: String

    private var result: String {
        switch store.connectionState {
        case .connected: return "电脑在线"
        case .unreachable: return "无法连接电脑"
        case .credentialInvalid: return "配对已失效"
        default: return ""
        }
    }

    var body: some View {
        Button {
            dismissKeyboard()
            Task { await store.testHostConnection(overrideBaseURL: manualURL) }
        } label: {
            HStack {
                if store.isTestingConnection {
                    Text("正在检测…")
                    Spacer()
                    ProgressView()
                } else {
                    SettingsValue(title: "测试连接", value: result, color: store.connectionState.isConnected
                                  ? store.palette.mute : store.palette.danger, valueFont: .subheadline)
                }
            }.frame(minHeight: 32).contentShape(Rectangle())
        }.disabled(store.syncBusy).accessibilityIdentifier("sync.test")
    }
}

struct PairingDraft {
    var url = ""
    var fingerprint = ""
    var code = ""
    var hostID: String?

    mutating func fill(from raw: String) {
        guard let parsed = try? PairingQRPayload.parse(from: raw) else { return }
        url = parsed.url ?? ""
        fingerprint = parsed.certFingerprint ?? ""
        hostID = parsed.hostInstanceId
        code = parsed.pairCode
    }
}

struct PairingScanner: View {
    @ObservedObject var store: AppStore
    @Binding var draft: PairingDraft
    @Binding var scanning: Bool

    var body: some View {
        QRScannerSheet(onScanned: { code in
            scanning = false
            Task { @MainActor in
                if await store.pairFromQRPayload(code) { draft = PairingDraft() }
                else { draft.fill(from: code) }
            }
        }, onCancel: { scanning = false })
    }
}

struct PairedComputerView: View {
    @ObservedObject var store: AppStore
    @Binding var manualURL: String
    @Binding var draft: PairingDraft
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var reviewingModels = false
    @State private var confirmUnpair = false
    @State private var removing = false

    private var palette: LifePrismPalette { store.palette }
    private var paired: Bool { store.pairedCredential != nil }

    var body: some View {
        List {
            if let error = store.lastErrorBanner ?? store.keychainWarning {
                Section { SyncWarning(text: error, palette: palette) }.listRowBackground(palette.card)
            }
            Section {
                if paired {
                    SettingsValue(title: "已配对", value: store.pairedHostDisplayName, color: palette.mute)
                    LANConnectionTest(store: store, manualURL: manualURL)
                    Button("从电脑导入模型配置") { reviewingModels = true }
                }
                Button(paired ? "重新扫码配对" : "扫码配对") {
                    store.lastErrorBanner = nil
                    scanning = true
                }
                NavigationLink("手动配对") { ManualPairingView(store: store, draft: $draft) }
                if store.isPairing { ProgressView("正在配对…") }
            }.listRowBackground(palette.card)
            if paired {
                Section {
                    DisclosureGroup("局域网地址") {
                        TextField("临时地址（可选）", text: $manualURL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        if let url = store.pairedCredential?.baseUrl {
                            Text(url).font(.caption.monospaced()).foregroundStyle(palette.mute).textSelection(.enabled)
                        }
                        Button("重新扫描") {
                            store.restartBonjourDiscovery(clearResolved: true)
                            store.showToast("已重新扫描局域网")
                        }
                    }
                }.listRowBackground(palette.card)
            }
            if paired || store.keychainCorrupt {
                Section {
                    Button(paired ? "解除配对" : "清除本地凭据", role: .destructive) { confirmUnpair = true }
                        .foregroundStyle(palette.danger).accessibilityIdentifier("pc.unpair")
                }.listRowBackground(palette.card)
            }
        }
        .disabled(store.syncBusy || removing)
        .settingsPage(palette)
        .navigationTitle("配对电脑").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $scanning) { PairingScanner(store: store, draft: $draft, scanning: $scanning) }
        .sheet(isPresented: $reviewingModels) { ProviderImportView(store: store) }
        .alert(paired ? "解除与「\(store.pairedHostDisplayName)」的配对？" : "清除本地配对凭据？",
               isPresented: $confirmUnpair) {
            Button("取消", role: .cancel) {}
            Button(paired ? "解除配对" : "清除凭据", role: .destructive) {
                removing = true
                Task { @MainActor in
                    await store.unpairAsync()
                    removing = false
                    if !paired && !store.keychainCorrupt {
                        draft = PairingDraft()
                        manualURL = ""
                        dismiss()
                    }
                }
            }.accessibilityIdentifier("pc.confirmUnpair")
        } message: {
            Text("本机记录和云端连接会保留。再次使用局域网同步时，需要重新配对。")
        }
    }
}

struct ManualPairingView: View {
    @ObservedObject var store: AppStore
    @Binding var draft: PairingDraft
    @Environment(\.dismiss) private var dismiss
    @State private var deviceName = ""
    @State private var pasteError: String?

    var body: some View {
        Form {
            if let error = pasteError ?? store.lastErrorBanner {
                Section { SyncWarning(text: error, palette: store.palette) }.listRowBackground(store.palette.card)
            }
            Section {
                Button("从剪贴板粘贴配对信息") {
                    guard let raw = UIPasteboard.general.string else { pasteError = "剪贴板为空"; return }
                    pasteError = nil
                    submit(payload: raw)
                }
                ForEach(store.discoveredHosts) { host in
                    Button {
                        draft.url = host.baseURLString
                        draft.hostID = host.hostInstanceId
                    } label: {
                        Label(host.baseURLString, systemImage: "arrow.down.circle")
                    }
                }
            }.listRowBackground(store.palette.card)
            Section {
                TextField("电脑地址（必填）", text: $draft.url).keyboardType(.URL)
                TextField("TLS 证书指纹（必填）", text: $draft.fingerprint).keyboardType(.asciiCapable)
                SecureField("一次性配对码（必填）", text: $draft.code).keyboardType(.asciiCapable)
                TextField("本机名称（可选）", text: $deviceName)
                if store.isPairing { ProgressView("正在配对…") }
                else {
                    Button("发起配对") { submit() }
                        .disabled(draft.url.isEmpty || draft.fingerprint.isEmpty || draft.code.isEmpty)
                }
            }.listRowBackground(store.palette.card)
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(store.syncBusy).settingsPage(store.palette)
        .navigationTitle("手动配对").navigationBarTitleDisplayMode(.inline)
        .onAppear { deviceName = store.localDeviceName }
    }

    private func submit(payload: String? = nil) {
        dismissKeyboard()
        pasteError = nil
        Task { @MainActor in
            let success: Bool
            if let payload {
                success = await store.pairFromQRPayload(payload, deviceDisplayName: deviceName)
                if !success { draft.fill(from: payload) }
            } else {
                success = await store.pairWithHost(baseURLString: draft.url, certFingerprint: draft.fingerprint,
                    pairCode: draft.code, deviceDisplayName: deviceName, expectedHostInstanceId: draft.hostID)
            }
            if success {
                draft = PairingDraft()
                dismiss()
            }
        }
    }
}
