import LifePrismAdapters
import LifePrismShared
import SwiftUI

struct ProviderImportView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var review: ProviderImportPreview?
    @State private var busy = false
    @State private var replace = false
    @State private var notice = ""

    var body: some View {
        NavigationStack {
            List {
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if !notice.isEmpty { Text(notice).foregroundColor(.secondary) }
                if let review {
                    offerDetails(review)
                } else if !busy {
                    Button("重新查看") { Task { await load() } }
                }
                if !store.models.isEmpty {
                    Section("本机模型服务") {
                        ForEach(store.models) { service in
                            DisclosureGroup(service.name) {
                                Text(service.baseURL).font(.caption)
                                ForEach(service.models, id: \.self) { Text($0) }
                                Text(service.hasKey ? "密钥已保存在本机钥匙串" : "在聊天模型设置中补充密钥")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .disabled(busy)
            .navigationTitle(review == nil ? "模型配置" : "确认导入模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .tint(store.palette.brand)
        .task { await load() }
    }

    @ViewBuilder private func offerDetails(_ preview: ProviderImportPreview) -> some View {
        let offer = preview.offer
        Section("来自 \(offer.hostInstanceId)") {
            ForEach(offer.providers) { service in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(service.name).font(.headline)
                        Spacer()
                        Text(service.includesKey ? "含密钥" : "仅配置").font(.caption).foregroundColor(.secondary)
                    }
                    Text(service.baseURL).font(.subheadline)
                    Text(service.adapter == "anthropic" ? "Anthropic" : "OpenAI 兼容")
                        .font(.caption).foregroundColor(.secondary)
                    Text(service.models.joined(separator: "、")).font(.caption).foregroundColor(.secondary)
                }.padding(.vertical, 4)
            }
        }
        Section {
            Label(offer.includeKeys ? "包含的密钥将存入本机钥匙串。解除配对不会撤销已导入的密钥。" :
                    "不含密钥。同地址、同协议的已有密钥将保留，新服务需要手动填写。",
                  systemImage: "lock.shield")
                .font(.footnote).foregroundColor(.secondary)
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let expiry = (try? parseUtcMicros(offer.expiresAt)) ?? 0
                let seconds = Int(ceil(Double(expiry) / 1_000_000 - tick.date.timeIntervalSince1970))
                VStack(spacing: 12) {
                    Text(seconds > 0 ? "剩余 \(seconds) 秒" : "授权已过期，请在电脑重新授权")
                        .font(.caption.monospacedDigit()).foregroundColor(.secondary)
                    if seconds > 0 {
                        Button {
                            if preview.replacements.isEmpty { Task { await respond(preview, accept: true) } }
                            else { replace = true }
                        } label: {
                            Text(preview.replacements.isEmpty ? "确认导入" : "继续")
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Button("重新查看") { Task { await load() } }.buttonStyle(.borderless)
                    }
                }
            }
            Button("拒绝此次导入", role: .destructive) {
                Task { await respond(preview, accept: false) }
            }
        }
        .alert("替换已有配置？", isPresented: $replace) {
            Button("返回核对", role: .cancel) {}
            Button("替换并导入", role: .destructive) {
                Task { await respond(preview, accept: true) }
            }
        } message: {
            Text("本机已有 \(preview.replacements.joined(separator: "、"))。此次导入将替换对应配置和随附的密钥。"
                + (preview.changedEndpoints.isEmpty ? "" :
                   "\n\(preview.changedEndpoints.joined(separator: "、")) 的接口已更改，将移除旧密钥与系统提示词。"))
        }
    }

    @MainActor private func load() async {
        guard !busy, let importer = store.providerImporter else { return }
        busy = true
        defer { busy = false }
        review = nil
        notice = ""
        await store.refreshModels()
        do {
            review = try await importer.pending()
            if review == nil { notice = "没有待导入的配置。请在 Windows「设备与同步」中选择本机，点击「发送模型配置」。" }
        } catch { notice = "暂时无法获取配置，请检查连接及电脑授权。" }
    }

    @MainActor private func respond(_ preview: ProviderImportPreview, accept: Bool) async {
        guard !busy, let importer = store.providerImporter else { return }
        busy = true
        defer { busy = false }
        do {
            if accept {
                let result = try await importer.accept(preview, replace: !preview.replacements.isEmpty)
                await store.refreshModels()
                notice = result == .imported ? "已导入 \(preview.offer.providers.count) 个模型服务。" :
                    "已保存到本机，电脑未收到回执。无需再次导入。"
            } else {
                try await importer.decline(preview)
                notice = "已拒绝此次导入。"
            }
        } catch { notice = "本次操作未完成，请核对本机配置并重新查看授权。" }
        review = nil
    }
}
