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

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(store.palette.brand)
                        .padding(.top, 2)
                    Text("密钥只保存在本机钥匙串。日常同步不传输密钥。可在「配对与同步」中导入电脑单独授权的在线模型。")
                        .font(.caption)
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
                HStack(spacing: 8) {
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

                TextField("Base URL", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.callout.monospaced())

                TextField("模型名称（如 deepseek-chat / gpt-4o-mini）", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())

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
                    }
                    .buttonStyle(.plain)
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
                            Text("保存到本机 Keychain")
                                .font(.headline)
                        }
                        Spacer()
                    }
                }
                .disabled(isSaving || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if hasStoredConfig {
                    Button("移除当前模型服务和密钥", role: .destructive) {
                        Task { await clearConfig() }
                    }
                }
            }
        }
        .navigationTitle("聊天模型")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await store.refreshModels()
            await loadExisting()
        }
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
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
            statusBanner = "读取 Keychain 失败：\(error.localizedDescription)"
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
            statusBanner = "已安全保存到本机 Keychain。"
            store.showToast("已保存聊天模型配置")
        } catch {
            isError = true
            statusBanner = "保存失败：\(error.localizedDescription)"
        }
    }

    private func clearConfig() async {
        do {
            try await store.clearLlmConfig()
            hasStoredConfig = false
            await loadExisting()
            isError = false
            statusBanner = "已从本机 Keychain 清除密钥。"
            store.showToast("已清除模型密钥")
        } catch {
            isError = true
            statusBanner = "清除失败：\(error.localizedDescription)"
        }
    }
}
