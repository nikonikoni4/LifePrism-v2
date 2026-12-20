import LifePrismShared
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
                    Text("BYOK（自带密钥）配置仅存储在当前设备的 iOS Keychain（ThisDeviceOnly），绝不写入本地数据库，也绝不通过局域网同步。")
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
                    Button("清除已保存的模型密钥", role: .destructive) {
                        Task { await clearConfig() }
                    }
                }
            }
        }
        .navigationTitle("聊天模型")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadExisting()
        }
    }

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
    }

    private func loadExisting() async {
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
            apiKey = ""
            isError = false
            statusBanner = "已从本机 Keychain 清除密钥。"
            store.showToast("已清除模型密钥")
        } catch {
            isError = true
            statusBanner = "清除失败：\(error.localizedDescription)"
        }
    }
}
