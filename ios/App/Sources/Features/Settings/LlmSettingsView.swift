import LifePrismShared
import LifePrismAdapters
import SwiftUI

struct LlmSettingsView: View {
    @ObservedObject var store: AppStore

    @State private var providerKind: LlmProviderKind = .openAICompatible
    @State private var baseURL: String = "https://api.deepseek.com/v1"
    @State private var model: String = "deepseek-chat"
    @State private var apiKey: String = ""
    @State private var systemPrompt: String = ""
    @State private var showKey: Bool = false
    @State private var hasStoredConfig: Bool = false
    @State private var statusBanner: String?
    @State private var isError: Bool = false
    @State private var isSaving: Bool = false
    @State private var confirmRemoval = false
    @State private var loaded = false
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(store.palette.brand)
                        .padding(.top, 2)
                    Text("密钥保存在本机钥匙串，不参与日常同步。也可以在「配对与同步」中从电脑导入已授权的模型。")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }

            if let msg = statusBanner {
                Section {
                    Text(msg)
                        .font(.caption)
                        .foregroundColor(isError ? .red : .green)
                }
            }

            if !store.models.isEmpty {
                Section("本机模型服务") {
                    ForEach(store.models) { service in
                        Menu {
                            ForEach(service.models, id: \.self) { name in
                                Button {
                                    Task { await select(service.id, name) }
                                } label: {
                                    if name == service.selectedModel { Label(name, systemImage: "checkmark") }
                                    else { Text(name) }
                                }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(service.name)
                                    Text(service.hasKey ? "密钥已保存" : "待填写密钥").font(.caption).foregroundColor(.secondary)
                                }
                                Spacer()
                                if let name = service.selectedModel { Text(name).lineLimit(1) }
                                Image(systemName: "chevron.up.chevron.down")
                            }
                        }
                    }
                }
            }

            Section("快速预设") {
                let layout = textSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    presetChip("DeepSeek") {
                        providerKind = .openAICompatible
                        baseURL = "https://api.deepseek.com/v1"
                        model = "deepseek-chat"
                    }
                    presetChip("OpenAI") {
                        providerKind = .openAICompatible
                        baseURL = "https://api.openai.com/v1"
                        model = "gpt-4o-mini"
                    }
                    presetChip("Anthropic") {
                        providerKind = .anthropic
                        baseURL = "https://api.anthropic.com"
                        model = "claude-sonnet-4-5"
                    }
                }
            }

            Section("服务参数") {
                Picker("接口协议", selection: $providerKind) {
                    Text("OpenAI 兼容").tag(LlmProviderKind.openAICompatible)
                    Text("Anthropic").tag(LlmProviderKind.anthropic)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("服务地址").font(.subheadline).foregroundStyle(.secondary)
                    TextField("Base URL", text: $baseURL)
                        .accessibilityLabel("服务地址")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.callout.monospaced())
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("模型名称").font(.subheadline).foregroundStyle(.secondary)
                    TextField("例如 deepseek-chat", text: $model)
                        .accessibilityLabel("模型名称")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                }

                HStack {
                    if showKey {
                        TextField("API Key", text: $apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout.monospaced())
                    } else {
                        SecureField("API Key", text: $apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Button {
                        showKey.toggle()
                    } label: {
                        Image(systemName: showKey ? "eye.slash" : "eye")
                            .foregroundColor(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showKey ? "隐藏密钥" : "显示密钥")
                }
            }

            Section("系统提示词（可选）") {
                TextEditor(text: $systemPrompt)
                    .frame(minHeight: 84)
                    .font(.callout)
            }

            Section {
                Button {
                    Task { await saveConfig() }
                } label: {
                    HStack {
                        Spacer()
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("保存模型")
                                .font(.headline)
                        }
                        Spacer()
                    }
                }
                .disabled(isSaving || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredConfig {
                    Button("移除当前模型服务和密钥", role: .destructive) {
                        confirmRemoval = true
                    }
                }
            }
        }
        .disabled(!loaded || isSaving)
        .overlay { if !loaded { ProgressView("读取配置…") } }
        .alert("移除当前模型服务和密钥？", isPresented: $confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { Task { await clearConfig() } }
        } message: {
            Text("移除后需重新配置此服务，已有会话会保留。")
        }
        .navigationTitle("聊天模型")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !loaded else { return }
            await store.refreshModels()
            await loadExisting()
            loaded = true
        }
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline.weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.regular)
    }

    private func select(_ id: String, _ name: String) async {
        do {
            try await store.selectModel(id: id, model: name)
            statusBanner = nil
            await loadExisting()
        } catch { store.showToast("无法切换模型，请重试") }
    }

    private func loadExisting() async {
        showKey = false
        apiKey = ""
        systemPrompt = ""
        do {
            if let existing = try await store.loadLlmConfig() {
                providerKind = existing.providerKind
                baseURL = existing.baseURL
                model = existing.model
                apiKey = existing.apiKey
                systemPrompt = existing.systemPrompt
                hasStoredConfig = true
            }
        } catch {
            statusBanner = "读取本机钥匙串失败：\(error.localizedDescription)"
            isError = true
        }
    }

    private func saveConfig() async {
        isSaving = true
        defer { isSaving = false }
        let cfg = LlmProviderConfig(
            providerKind: providerKind,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            systemPrompt: systemPrompt
        )
        do {
            try await store.saveLlmConfig(cfg)
            hasStoredConfig = true
            isError = false
            statusBanner = nil
            showKey = false
            store.showToast("已保存聊天模型配置")
        } catch {
            isError = true
            statusBanner = "保存失败：\(error.localizedDescription)"
        }
    }

    private func clearConfig() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.clearLlmConfig()
            hasStoredConfig = false
            await loadExisting()
            isError = false
            statusBanner = nil
            store.showToast("已清除模型密钥")
        } catch {
            isError = true
            statusBanner = "清除失败：\(error.localizedDescription)"
        }
    }
}
