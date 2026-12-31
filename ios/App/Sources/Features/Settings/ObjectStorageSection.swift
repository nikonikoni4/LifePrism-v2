import LifePrismBootstrap
import LifePrismShared
import SwiftUI
import SyncContext

struct ObjectStorageSection: View {
    @ObservedObject var store: AppStore
    @State private var config = MobileS3Settings()
    @State private var state: MobileS3Status?
    @State private var offer: S3ConfigOffer?
    @State private var pending: MobileS3Action?
    @State private var recovery = ""
    @State private var password = ""
    @State private var result = ""
    @State private var busy = false
    @State private var failureMessage: String?
    @AccessibilityFocusState private var errorFocused: Bool
    @State private var expanded = false

    private var palette: LifePrismPalette { store.palette }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let failureMessage {
                Label(failureMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityFocused($errorFocused)
                    .onAppear { errorFocused = true }
            }
            if state?.canRetryGrant == true || (state?.ready == true && state?.restore != "idle") {
                Button("重试连接") {
                    run { service in try await service.retryGrant(); return "已接入云端同步" }
                }
            }
            if let state, state.ready {
                status(state)
            }
            if store.pairedCredential != nil {
                Button("从已配对电脑导入") {
                    run { service in
                        let incoming = try await service.preview()
                        if let incoming, incoming.fullAccess {
                            offer = nil
                            store.presentInvitation(incoming)
                            return ""
                        }
                        offer = incoming
                        return offer == nil ? "请先在电脑上授权" : ""
                    }
                }
                if let offer { preview(offer) }
            }
            DisclosureGroup("连接设置", isExpanded: $expanded) { manual }
            if state?.ready == true {
                DisclosureGroup("移除这台手机") { recoveryControls }
            } else {
                unlock
                Button("加入保险库") { pending = .join }
                Text(joinHint)
                    .font(.footnote).foregroundStyle(palette.mute)
            }
            if let warning = state?.storageWarning {
                Text(warning).font(.footnote).foregroundStyle(palette.mute)
            }
            if busy { ProgressView() }
            if !result.isEmpty {
                Text(result).font(.footnote).textSelection(.enabled).foregroundStyle(palette.mute)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(palette.brand)
        .disabled(busy || store.receivingStorage)
        .task(id: store.storageRevision) { await reload() }
        .confirmationDialog("确认继续？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { action in
            Button("继续", role: action == .rejoin ? .destructive : nil) { perform(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == .retire ? "本机会停止发布，请将退服票据交给主电脑。" :
                action == .rejoin ? "将备份当前数据并重建本机数据库，差异会保留在隔离目录。" :
                "空设备将从远端恢复，已有记录的设备会先创建安全备份。")
        }
    }

    private var joinHint: String {
        if config.endpoint.isEmpty { return "先从已配对电脑导入配置，或在连接设置中手动填写。" }
        guard state?.hasAccessKeys == true else {
            return "尚未保存存储访问密钥。请在电脑上点击「授权云端同步」重新发送，或手动填写。"
        }
        if state?.hasWriteGrant == true { return "已收到电脑的解密与写入授权，可直接加入，无需填写恢复密钥。" }
        return "已保存访问密钥。要双向同步，请在电脑上点击「授权云端同步」。仅输入恢复密钥会以只读方式加入。"
    }

    private func status(_ state: MobileS3Status) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if state.freeze != "none" { Text("发布已冻结").foregroundStyle(palette.danger) }
            if state.restore != "idle" { Text("恢复尚未完成").foregroundStyle(palette.danger) }
            if state.missing > 0 || state.corrupt > 0 {
                Text("备份缺失 \(state.missing) 项，损坏 \(state.corrupt) 项").foregroundStyle(palette.danger)
            }
            HStack {
                Text(state.paused ? "自动同步已暂停" : (state.writable ? "已连接" : "只读恢复"))
                    .foregroundStyle(state.paused ? palette.danger : palette.ink)
                Spacer()
                Button("立即同步") { perform(.sync) }
            }
            Toggle("自动同步", isOn: Binding(get: { state.automatic }, set: { enabled in
                run { service in try await service.setAutomatic(enabled); return "" }
            }))
            if state.pending > 0 { Text("待上传 \(state.pending) 条").font(.footnote) }
        }
    }

    private func preview(_ offer: S3ConfigOffer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(offer.bucket + " · " + offer.region).font(.headline)
            Text(offer.endpoint + "/" + offer.prefix).font(.footnote)
            Text(offer.credentials ? "包含访问凭据" : "需手动填写访问凭据")
            Text(offer.decryption ? (offer.write ? "允许解密全部历史并写入" : "允许解密全部历史，只读") : "不含解密授权")
            HStack {
                Button(config.endpoint.isEmpty ? "领取一次" : "确认替换本机配置") {
                    run { service in
                        try await service.respond(offer, accept: true)
                        self.offer = nil
                        expanded = !offer.credentials
                        return "已导入，请检查连接后加入保险库"
                    }
                }
                Spacer()
                Button("拒绝", role: .destructive) {
                    run { service in try await service.respond(offer, accept: false); self.offer = nil; return "" }
                }
            }
        }
    }

    private var manual: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("HTTPS 端点（必填）", text: $config.endpoint).keyboardType(.URL)
            TextField("区域（必填）", text: $config.region)
            TextField("存储桶（必填）", text: $config.bucket)
            TextField("目录前缀（可选）", text: $config.prefix)
            SecureField("访问密钥 ID", text: $config.accessKey)
            SecureField("访问密钥", text: $config.secretKey)
            Text(state?.hasAccessKeys == true ? "访问密钥已保存在钥匙串。位置不变时，两项密钥留空即可继续使用。" : "请填写存储商提供的访问密钥 ID 和访问密钥。")
                .font(.footnote).foregroundStyle(palette.mute)
            Button("保存并检测连接") {
                run { service in try await service.configure(config); return try await service.perform(.probe) }
            }
        }.padding(.top, 12).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private var unlock: some View {
        Group {
            SecureField("恢复密钥（已授权可留空）", text: $recovery)
            DisclosureGroup("旧库解锁选项") { SecureField("附加口令（设置过才需要）", text: $password) }
        }
    }

    private var recoveryControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if state?.freeze == "none" {
                Button("准备退服", role: .destructive) { pending = .retire }
            } else {
                Button("确认电脑已退服本机") { perform(.complete) }
                unlock
                Button("取消退服") { perform(.unfreeze) }
            }
        }.padding(.top, 12)
    }

    private func perform(_ action: MobileS3Action) {
        run { service in try await service.perform(action, recovery: recovery, passphrase: password) }
    }

    @MainActor private func reload() async {
        guard let service = store.objectStorage else { return }
        state = try? await service.status()
        if let value = try? await service.settings() { config = value }
        await store.refreshStorageStatus()
    }

    private func run(_ operation: @escaping @MainActor (MobileObjectStorage) async throws -> String) {
        guard let service = store.objectStorage, !busy else { return }
        busy = true
        result = ""
        failureMessage = nil
        Task { @MainActor in
            do { result = try await operation(service) }
            catch { failureMessage = storageFailureMessage(error) }
            config.accessKey = ""
            config.secretKey = ""
            recovery = ""
            password = ""
            await reload()
            busy = false
        }
    }
}

func storageFailureMessage(_ error: Error) -> String {
    guard let failure = error as? SyncCoreError else { return "操作未完成，请检查网络后重试。" }
    switch failure.code {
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
    default: return "对象存储操作未完成（\(failure.code)）。请保留此错误码以便排查。"
    }
}
