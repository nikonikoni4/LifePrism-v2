import LifePrismBootstrap
import LifePrismShared
import SwiftUI
import SyncContext

/// Maintenance and manual configuration. Daily sync actions live on Device & Sync.
struct ObjectStorageSection: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    private let manual: Bool
    @State private var config = MobileS3Settings()
    @State private var savedLocation = MobileS3Settings()
    @State private var offer: S3ConfigOffer?
    @State private var pending: MobileS3Action?
    @State private var recovery = ""
    @State private var password = ""
    @State private var message = ""
    @State private var busy = false
    @State private var loading = true
    @State private var failureMessage: String?
    @State private var retirementTicket: String?
    @AccessibilityFocusState private var errorFocused: Bool

    init(store: AppStore, manual: Bool = false, initialOffer: S3ConfigOffer? = nil) {
        self.store = store
        self.manual = manual
        _offer = State(initialValue: initialOffer)
    }

    private var palette: LifePrismPalette { store.palette }
    private var state: MobileS3Status? { store.storageStatus }
    private var removed: Bool { state?.haltReason == "LOCAL_SLOT_REVOKED_OR_RETIRED" }
    private var ready: Bool { state?.ready == true }
    private var canReuse: Bool {
        state?.hasAccessKeys == true && config.endpoint == savedLocation.endpoint &&
            config.region == savedLocation.region && config.bucket == savedLocation.bucket &&
            config.prefix == savedLocation.prefix
    }
    private var saved: Bool { canReuse && config.accessKey.isEmpty && config.secretKey.isEmpty }

    var body: some View {
        ScrollViewReader { scroll in
            List {
                if let failureMessage {
                    Section {
                        SyncWarning(text: failureMessage, palette: palette)
                            .accessibilityFocused($errorFocused).id("cloud.error")
                            .onAppear { errorFocused = true }
                    }.listRowBackground(palette.card)
                }
                if busy || loading {
                    Section { ProgressView(busy ? "正在处理…" : "正在读取连接…") }.listRowBackground(palette.card)
                } else if !message.isEmpty {
                    Section { Text(message).font(.callout).foregroundStyle(palette.mute) }.listRowBackground(palette.card)
                }
                if !loading && store.storageStatusUnavailable {
                    Section {
                        SyncWarning(text: "暂时无法读取本机保存的连接，请解锁手机后重试。", palette: palette)
                        Button("重新读取连接") { Task { await reload() } }
                    }.listRowBackground(palette.card)
                } else if !loading {
                    if manual { configuration } else { maintenance }
                }
            }
            .onChange(of: failureMessage) { error in
                if error != nil { scroll.scrollTo("cloud.error", anchor: .top) }
            }
            .settingsPage(palette)
            .disabled(busy || loading || store.syncBusy)
        }
        .navigationTitle(manual ? "连接设置" : "云端连接").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .task(id: store.storageRevision) { await reload() }
        .confirmationDialog("确认继续？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { action in
            if action == .retire {
                Button("准备移除", role: .destructive) { perform(.retire) }
            } else {
                Button(state?.hasWriteGrant == true ? "加入云端" : "只读接入") { perform(.join) }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == .retire
                 ? "手机将暂停上传。请将移除凭证交给主电脑确认，或用恢复密钥取消。本机记录会保留。"
                 : "空设备将从云端恢复，已有记录的设备会先创建安全备份。")
        }
    }

    @ViewBuilder private var maintenance: some View {
        if let state {
            if state.canRetryGrant || (state.ready && state.restore != "idle") {
                Section {
                    Button("重试连接") {
                        run(refreshData: true) { service in
                            try await service.retryGrant()
                            return "已接入云端同步"
                        }
                    }
                }.listRowBackground(palette.card)
            }
            if state.missing > 0 || state.corrupt > 0 {
                Section {
                    SyncWarning(text: "云端备份缺失 \(state.missing) 项，损坏 \(state.corrupt) 项。", palette: palette)
                }.listRowBackground(palette.card)
            }
            if let warning = state.storageWarning {
                Section { Text(warning).font(.callout).foregroundStyle(palette.warning) }
                    .listRowBackground(palette.card)
            }
        }
        if let offer { preview(offer) }
        Section {
            if ready {
                SettingsValue(title: "存储桶", value: state?.bucket ?? "", color: palette.mute)
            }
            if store.pairedCredential != nil && (state?.freeze ?? "none") == "none" && offer == nil {
                Button("从已配对电脑导入") {
                    run { service in
                        guard let incoming = try await service.preview() else {
                            return "请先在电脑上点击「授权云端同步」。"
                        }
                        if incoming.fullAccess { store.presentInvitation(incoming) }
                        else { offer = incoming }
                        return ""
                    }
                }.accessibilityIdentifier("cloud.import")
            }
            NavigationLink("连接设置") { ObjectStorageSection(store: store, manual: true) }
        }.listRowBackground(palette.card)
        if let state, state.ready {
            if removed {
                Section { SyncWarning(text: "电脑已移除这台手机的写入授权。", palette: palette) }
                    .listRowBackground(palette.card)
            } else if state.freeze == "frozen_for_retirement" {
                removalProgress
            } else if state.freeze != "none" {
                Section { Text("云端连接正在变更，上传已暂停。") }.listRowBackground(palette.card)
            } else if state.writable && state.restore == "idle" && state.haltReason == nil {
                Section {
                    Button("移除这台手机", role: .destructive) { pending = .retire }
                        .foregroundStyle(palette.danger)
                }.listRowBackground(palette.card)
            }
        }
    }

    private func preview(_ incoming: S3ConfigOffer) -> some View {
        Section {
            Text(incoming.bucket + " · " + incoming.region).font(.headline)
            Text(incoming.endpoint + "/" + incoming.prefix).font(.footnote)
            Text(incoming.credentials ? "包含访问凭据" : "需手动填写访问凭据")
            Text(incoming.decryption ? (incoming.write ? "允许解密全部历史并写入" : "允许解密全部历史，只读") : "不含解密授权")
            Button(config.endpoint.isEmpty ? "领取一次" : "确认替换本机配置") {
                run { service in
                    try await service.respond(incoming, accept: true)
                    offer = nil
                    return "已导入，请在连接设置中检查并加入。"
                }
            }
            Button("拒绝", role: .cancel) {
                run { service in
                    try await service.respond(incoming, accept: false)
                    offer = nil
                    return ""
                }
            }
        } header: { Text("电脑邀请") }
        .listRowBackground(palette.card)
    }

    @ViewBuilder private var configuration: some View {
        Section {
            TextField("HTTPS 端点（必填）", text: $config.endpoint).keyboardType(.URL)
            TextField("区域（必填）", text: $config.region)
            TextField("存储桶（必填）", text: $config.bucket)
            TextField("目录前缀（可选）", text: $config.prefix)
        } header: { Text("存储位置") }
        .textInputAutocapitalization(.never).autocorrectionDisabled().listRowBackground(palette.card)

        Section {
            SecureField(canReuse ? "访问密钥 ID（可留空）" : "访问密钥 ID（必填）", text: $config.accessKey)
            SecureField(canReuse ? "访问密钥（可留空）" : "访问密钥（必填）", text: $config.secretKey)
            Button("保存并检测连接") {
                run { service in
                    try await service.configure(config)
                    return try await service.perform(.probe)
                }
            }.disabled(config.endpoint.isEmpty || config.region.isEmpty || config.bucket.isEmpty ||
                (!saved && (config.accessKey.isEmpty || config.secretKey.isEmpty)))
        } header: { Text("访问凭据") } footer: {
            if canReuse { Text("两项留空会继续使用钥匙串中已保存的密钥。") }
            if let warning = state?.storageWarning { Text(warning).foregroundStyle(palette.warning) }
        }.textInputAutocapitalization(.never).autocorrectionDisabled().listRowBackground(palette.card)

        if !ready && saved {
            Section {
                if state?.hasDecryptionGrant != true { unlock }
                Button(state?.hasWriteGrant == true ? "加入云端" : "只读接入") { pending = .join }
                    .disabled(state?.hasDecryptionGrant != true && recovery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: {
                Text(state?.hasDecryptionGrant == true ? "已收到电脑的解密授权，无需填写恢复密钥。"
                     : "恢复密钥仅用于只读接入。要双向同步，请在电脑上点击「授权云端同步」。")
            }.listRowBackground(palette.card)
        }
    }

    @ViewBuilder private var unlock: some View {
        SecureField("恢复密钥（必填）", text: $recovery)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        DisclosureGroup("旧库解锁选项") {
            SecureField("附加口令（设置过才需要）", text: $password)
        }
    }

    @ViewBuilder private var removalProgress: some View {
        Section {
            Text("等待电脑确认移除").foregroundStyle(palette.warning)
            if let retirementTicket {
                DisclosureGroup("移除凭证") {
                    Text(retirementTicket).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Button("检查电脑确认结果") { perform(.complete) }
        }.listRowBackground(palette.card)
        Section {
            DisclosureGroup("取消移除") {
                unlock
                Button("恢复这台手机的连接") { perform(.unfreeze) }.disabled(recovery.isEmpty)
            }
        }.listRowBackground(palette.card)
    }

    private func perform(_ action: MobileS3Action) {
        run(refreshData: action == .join, dismissAfter: action == .join) { service in
            let result = try await service.perform(action, recovery: recovery, passphrase: password)
            return action == .retire ? "" : result
        }
    }

    @MainActor private func reload() async {
        defer { loading = false }
        guard let service = store.objectStorage else { return }
        await store.refreshStorageStatus()
        guard !store.storageStatusUnavailable else { return }
        do {
            config = try await service.settings()
            failureMessage = nil
            savedLocation = config
            if state?.freeze == "frozen_for_retirement", !removed {
                retirementTicket = try await service.retirementTicket()
            } else { retirementTicket = nil }
        } catch { failureMessage = storageFailureMessage(error) }
    }

    private func run(refreshData: Bool = false, dismissAfter: Bool = false,
                     _ operation: @escaping @MainActor (MobileObjectStorage) async throws -> String) {
        guard let service = store.objectStorage, !busy else { return }
        dismissKeyboard()
        busy = true
        message = ""
        failureMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                message = try await operation(service)
                recovery = ""
                password = ""
                await reload()
                if refreshData {
                    store.selectSyncChannel(.cloud)
                    await store.notifyLocalMutation(blobsChanged: true)
                }
                if dismissAfter && store.storageReady {
                    store.showToast(message)
                    dismiss()
                }
            } catch {
                failureMessage = storageFailureMessage(error)
                await store.refreshStorageStatus()
                if refreshData { await store.notifyLocalMutation(blobsChanged: true) }
            }
        }
    }
}

func storageFailureMessage(_ error: Error) -> String {
    guard let failure = error as? SyncCoreError else { return "操作未完成，请检查网络后重试。" }
    return storageFailureMessage(code: failure.code)
}

func storageFailureMessage(code: String) -> String {
    switch code {
    case "S3_CHANGE_BUSY": return "手机已有绑定、未同步的更改或进行中的操作。请先完成同步，再重试授权。"
    case "VAULT_MISMATCH": return "云端位置与电脑授权的保险库不同，未切换连接。"
    case "INVALID_S3_CREDENTIALS": return "缺少有效的存储访问密钥。请在电脑上点击「授权云端同步」重新发送，或在连接设置中手动填写。"
    case "INVALID_S3_CONFIG", "S3_TLS_REQUIRED": return "请检查 HTTPS 端点、桶名和区域代码。七牛云华东浙江的区域代码为 cn-east-1。"
    case "MISSING_VAULT_CREDENTIALS": return "尚未获得解密授权。请在电脑上点击「授权云端同步」，或输入恢复密钥只读加入。"
    case let code where code.hasPrefix("INVALID_RECOVERY_KEY"):
                    return "请使用电脑建库时保存的 LP2- 恢复密钥，不能填写存储商的访问密钥。"
    case "AEAD_AUTH_FAILED": return "解密验证失败，请核对恢复密钥、附加口令和保险库。"
    case "S3_ACCESS_DENIED": return "存储商拒绝访问，请核对存储密钥、区域和桶权限。"
    case "S3_TLS_ERROR", "S3_REDIRECT_BLOCKED": return "无法验证存储端点，请检查 HTTPS 地址及所在区域。"
    case "S3_TRANSPORT_ERROR", "S3_AMBIGUOUS_WRITE": return "网络中断或无法确认写入结果，请在网络稳定后重新检测。"
    case "S3_RESPONSE_TOO_LARGE": return "存储服务返回的数据超过本次读取上限。请保留当前绑定并重试。若仍失败，请反馈错误码 S3_RESPONSE_TOO_LARGE。"
    case "S3_RANGE_UNSUPPORTED", "S3_RANGE_INVALID": return "存储服务未按请求返回指定的文件片段。请检查存储端点是否支持分段下载。"
    case "S3_PRECONDITION_FAILED", "S3_CONDITIONAL_CONFLICT": return "云端文件已更新。请等其他设备同步完成后再试。"
    case "S3_READBACK_MISMATCH", "S3_ETAG_MISMATCH": return "存储桶返回的文件内容或版本不一致，请重新检测。"
    case "S3_PROBE_STALE", "S3_PROBE_FAILED": return "存储桶读写验证未完成，请在连接设置中重新检测。"
    case "VAULT_NOT_FOUND", "ROSTER_NOT_FOUND": return "未找到完整的保险库，请核对存储桶和目录前缀，确认电脑已完成建库。"
    case "UNKNOWN_LOCAL_SLOT", "LOCAL_SLOT_UNAUTHORIZED": return "手机写入授权无效，请在电脑核对设备并重新授权。"
    case "VAULT_VERSION_MISMATCH": return "保险库版本不兼容，请确认电脑与手机使用相同版本的同步协议。"
    case "PRE_MERGE_SAFETY_BACKUP_REQUIRED": return "未完成加入前的本地备份，请检查手机剩余空间后重试。"
    case "S3_NOT_READY", "SYNC_BUSY": return "当前操作尚未就绪，请检查配对状态，等待已有同步完成后重试。"
    case "S3_BUCKET_SWITCH_REQUIRES_RESET": return "本机已绑定保险库，请使用原来的存储位置。"
    case "INVALID_S3_TRANSFER", "S3_TRANSFER_FAILED": return "导入未完成，请在电脑上重新授权。"
    case "RESTORE_IN_PROGRESS": return "恢复尚未完成，请在同步设置里重试。"
    case "LOCAL_SLOT_REVOKED_OR_RETIRED": return "电脑已移除这台手机的写入授权。"
    default: return "对象存储操作未完成（\(code)）。请保留此错误码以便排查。"
    }
}
