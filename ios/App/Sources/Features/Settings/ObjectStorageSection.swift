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
            if let state, state.ready {
                status(state)
            }
            if store.pairedCredential != nil {
                Button("从已配对电脑导入") {
                    run { service in
                        offer = try await service.preview()
                        return offer == nil ? "请先在电脑上授权" : ""
                    }
                }
                if let offer { preview(offer) }
            }
            DisclosureGroup("连接设置", isExpanded: $expanded) { manual }
            if state?.ready == true {
                DisclosureGroup("恢复与退服") { recoveryControls }
            } else {
                unlock
                Button("加入保险库") { pending = .join }
                Text("仅使用恢复密钥时可只读恢复。双向同步需要电脑授予设备写入权。")
                    .font(.footnote).foregroundStyle(palette.mute)
            }
            if busy { ProgressView() }
            if !result.isEmpty {
                Text(result).font(.footnote).textSelection(.enabled).foregroundStyle(palette.mute)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .tint(palette.brand)
        .disabled(busy)
        .task { await reload() }
        .confirmationDialog("确认继续？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { action in
            Button("继续", role: action == .rejoin ? .destructive : nil) { perform(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action == .retire ? "本机会停止发布，请将退服票据交给主电脑。" :
                action == .rejoin ? "将备份当前数据并重建本机数据库，差异会保留在隔离目录。" :
                "空设备将从远端恢复，已有记录的设备会先创建安全备份。")
        }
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
            Divider()
            HStack {
                Text(state.backup == "backup_complete" ? "备份已验证" : "备份尚未完整验证")
                Spacer()
                Button("验证") { perform(.verify) }
            }
            if let date = state.verified.flatMap(DateFormatters.utcMicrosToLocalDate) {
                Text("上次验证 \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(palette.mute)
            }
        }
    }

    private func preview(_ offer: S3ConfigOffer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(offer.bucket + " · " + offer.region).font(.headline)
            Text(offer.endpoint + "/" + offer.prefix).font(.footnote)
            Text(offer.credentials ? "包含访问凭据" : "需手动填写访问凭据")
            Text(offer.decryption ? "允许解密全部历史" : "不含解密授权")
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
            TextField("HTTPS 端点", text: $config.endpoint).keyboardType(.URL)
            TextField("区域", text: $config.region)
            TextField("存储桶", text: $config.bucket)
            TextField("目录前缀（可选）", text: $config.prefix)
            SecureField("访问密钥 ID", text: $config.accessKey)
            SecureField("访问密钥", text: $config.secretKey)
            Text("存储位置不变时，凭据可留空。更换位置请重新填写两项凭据。存储商可看到访问时间、频率和大小。")
                .font(.footnote).foregroundStyle(palette.mute)
            Button("保存并检测连接") {
                run { service in try await service.configure(config); return try await service.perform(.probe) }
            }
        }.padding(.top, 12).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private var unlock: some View {
        Group {
            SecureField("恢复密钥（已授权可留空）", text: $recovery)
            SecureField("附加口令（可选）", text: $password)
        }
    }

    private var recoveryControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("创建本地安全备份") { perform(.backup) }
            Button("从快照恢复") { pending = .restore }
            Button("隔离差异并重新加入") { pending = .rejoin }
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
            catch let failure as SyncCoreError {
                switch failure.code {
                case "INVALID_S3_CREDENTIALS": failureMessage = "请填写访问密钥 ID 和访问密钥，再试一次。"
                case "S3_BUCKET_SWITCH_REQUIRES_RESET": failureMessage = "本机已绑定保险库，请使用原来的存储位置。"
                case "INVALID_S3_TRANSFER", "S3_TRANSFER_FAILED": failureMessage = "导入未完成，请在电脑上重新授权。"
                case "RESTORE_IN_PROGRESS": failureMessage = "恢复尚未完成，请在「恢复与退服」中继续恢复。"
                default: failureMessage = "操作未完成，请检查连接设置和授权。"
                }
            } catch { failureMessage = "操作未完成，请检查网络后重试。" }
            config.accessKey = ""
            config.secretKey = ""
            recovery = ""
            password = ""
            await reload()
            busy = false
        }
    }
}
