import ChatContext
import LifePrismBootstrap
import LifePrismAdapters
import LifePrismShared
import SwiftUI

struct ChatView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var voice: VoiceOverlayController
    @ObservedObject var composer: ChatComposer
    @State private var history: [ChatTurnRecord] = []
    @State private var recordCards: [String: [ChatRecordCard]] = [:]
    @State private var activityDetail: ChatActivityDetail?
    @State private var openingRecord = false
    @State private var loaded: String?
    @State private var loadFailed = false
    @State private var modelsOpen = false
    @State private var following = true
    @State private var holding = false
    @State private var exitDragX: CGFloat = 0
    @State private var inputBarBounds = ChatInputBarBoundsRef()
    @FocusState private var typing: Bool

    private var id: String { store.activeChatSessionID }
    private var palette: LifePrismPalette { store.palette }
    private var current: LlmServiceSummary? { store.models.first { $0.selectedModel != nil } }
    private var draft: Binding<String> {
        let session = id
        return Binding(get: { composer.drafts[session] ?? "" }, set: { composer.drafts[session] = $0 })
    }
    private var photos: [ChatComposer.Photo] { composer.photos[id] ?? [] }
    private var currentTurn: ChatComposer.Turn? { composer.pending[id] }
    private var historyKey: String { "\(id)/\(store.dataVersion)/\(store.isChatRoot)" }

    private var exitVisualOffset: CGFloat {
        guard exitDragX > 0 else { return 0 }
        return min(140, exitDragX * 0.55)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            conversation
            inputBar
                .background(
                    ChatInputBarFrameAnchor(boundsRef: inputBarBounds)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
        }
        .background(palette.paper.ignoresSafeArea())
        .offset(x: exitVisualOffset)
        .shadow(color: exitDragX > 0 ? Color.black.opacity(0.14) : .clear, radius: 14, x: -4, y: 0)
        .background(
            ChatExitSwipeAnchor(
                isEnabled: store.isChatRoot && !voice.isVisible && !holding && !modelsOpen,
                inputBarBounds: inputBarBounds,
                onDragChanged: { dx in exitDragX = dx },
                onCommitExit: { goBack() },
                onDragCancelled: {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        exitDragX = 0
                    }
                }
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .foregroundColor(palette.ink)
        .tint(palette.brand)
        .sheet(isPresented: $modelsOpen) { ChatModelsView(store: store) }
        .sheet(item: $activityDetail) { detail in
            TimeEventDetailSheet(event: detail.event, lookup: detail.lookup, palette: palette,
                                 onDismiss: { activityDetail = nil })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(item: $composer.dictated) { item in
            Alert(title: Text("已有未发送的文字"), message: Text(item.text),
                  primaryButton: .default(Text("追加到原有草稿")) {
                      composer.drafts[item.session, default: ""] += "\n" + item.text
                      typing = true
                  }, secondaryButton: .cancel(Text("仅保留原草稿")))
        }
        .task(id: historyKey) { if store.isChatRoot { await reload() } }
        .task(id: store.isChatRoot) {
            if store.isChatRoot || store.isHomeRoot { await store.refreshModels() }
        }
        .onChange(of: composer.focusRequest) { _ in
            if store.isChatRoot && !composer.voiceMode { typing = true }
        }
        .onChange(of: store.isChatRoot) { active in
            if !active {
                typing = false
                exitDragX = 0
            }
        }
        .onChange(of: id) { _ in following = true; composer.voiceMode = false }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: goBack) {
                HStack(spacing: 1) {
                    Image(systemName: "chevron.left").font(.headline)
                    Text("返回")
                }.frame(height: 44)
            }.frame(width: 88, alignment: .leading)
            if store.models.isEmpty {
                Text(store.activeChatSessionName)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                Button { typing = false; modelsOpen = true } label: {
                    VStack(spacing: 2) {
                        Text(store.activeChatSessionName).font(.headline).foregroundColor(palette.ink)
                        HStack(spacing: 4) {
                            Text(current?.selectedModel ?? "选择聊天模型").truncationMode(.middle)
                            Image(systemName: "chevron.down").font(.caption2)
                        }.font(.caption).foregroundColor(palette.mute)
                    }.lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
                }.accessibilityHint("切换模型")
            }
            HStack(spacing: 0) {
                Button {
                    typing = false
                    store.push(.chatSessionsPlaceholder, in: .chat)
                } label: { Image(systemName: "bubble.left.and.bubble.right").frame(width: 44, height: 44) }
                    .accessibilityLabel("会话记录")
                Button {
                    typing = false
                    Task { await store.createChatSession() }
                } label: { Image(systemName: "square.and.pencil").frame(width: 44, height: 44) }
                    .accessibilityLabel("新建会话")
            }.disabled(composer.running)
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.bottom, 6)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            GeometryReader { bounds in
                ScrollView {
                    LazyVStack(spacing: 22) {
                        if loadFailed {
                            Button("读取失败，点此重试") { Task { await reload() } }
                        } else if loaded != id {
                            ProgressView()
                        } else if history.isEmpty && currentTurn == nil {
                            VStack(spacing: 12) {
                                ChatAvatar(size: 64)
                                Text("和小屿聊聊").font(.title3.bold())
                                if current?.hasKey != true {
                                    Text("可以先写草稿，设置模型后再发送")
                                        .font(.subheadline).foregroundColor(palette.mute)
                                        .multilineTextAlignment(.center)
                                }
                            }.frame(minHeight: bounds.size.height * 0.82)
                        } else {
                            ForEach(history) { turn in
                                turnView(question: turn.question, answer: turn.answer,
                                         reference: turn.reference, problem: turn.state == "completed" ? nil : "回复未完成",
                                         saved: turn)
                            }
                            if let turn = currentTurn {
                                turnView(question: turn.question, answer: turn.answer, reference: turn.retry?.reference, problem: turn.problem, pending: turn)
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                            .onAppear { following = true }
                    }
                    .padding(.horizontal, 18)
                    .frame(minHeight: bounds.size.height, alignment: .top)
                    .background(
                        ZStack {
                            ContinuousLongPressSurface(
                                minimumPressDuration: 0.22,
                                onTap: { typing = false },
                                onLongPressBegin: { holding = true; voice.beginHold(store: store) },
                                onCancelZoneChanged: { voice.setCancelZone($0) },
                                onLongPressEnd: { cancelled in
                                    holding = false
                                    voice.finishHold(cancelled: cancelled, store: store)
                                }
                            )
                            ChatScrollUpObserver(isHolding: holding) {
                                if following { following = false }
                            }
                            .allowsHitTesting(false)
                        }
                    )
                }
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .bottom) {
                    if !following {
                        Button {
                            following = true
                            withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                        } label: {
                            Image(systemName: "chevron.down").frame(width: 40, height: 40)
                                .background(palette.card, in: Circle()).shadow(radius: 3)
                        }.accessibilityLabel("回到最新消息").padding(.bottom, 6)
                    }
                }
                .onChange(of: history.last?.currentRunId) { _ in
                    if following { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: currentTurn?.answer) { text in
                    if text == "" { following = true }
                    if following { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: bounds.size.height) { _ in
                    if following {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func turnView(question: String, answer: String, reference: String?, problem: String?,
                          saved: ChatTurnRecord? = nil, pending: ChatComposer.Turn? = nil) -> some View {
        let keys = saved?.imageIds ?? pending?.retry?.imageIds ?? []
        let selected = pending?.photos ?? []
        return VStack(spacing: 19) {
            HStack {
                Spacer(minLength: 35)
                VStack(alignment: .leading, spacing: 5) {
                    if let reference { Label(reference, systemImage: "paperclip").font(.caption).lineLimit(2) }
                    if !keys.isEmpty || !selected.isEmpty {
                        ChatPhotoStrip(store: store, session: id, ids: keys, draft: selected)
                    }
                    if question != "[图片]" || keys.isEmpty && selected.isEmpty {
                        ChatMarkdownView(text: question, palette: palette, isUserBubble: true).equatable()
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(palette.soft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            HStack(alignment: .top, spacing: 10) {
                ChatAvatar(size: 29)
                VStack(alignment: .leading, spacing: 8) {
                    if !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ChatMarkdownView(text: answer, palette: palette).equatable()
                    }
                    else if problem == nil { ProgressView().controlSize(.small) }
                    if let saved, saved.state == "completed", let cards = recordCards[saved.currentRunId] {
                        ForEach(cards) { card in
                            ChatRecordButton(card: card, palette: palette) { openRecord(card.id) }
                        }
                    }
                    if let problem {
                        Text(problem).foregroundColor(palette.mute).font(.caption)
                        if pending != nil || (saved?.currentRunId == history.last?.currentRunId && currentTurn == nil) {
                            Button("重新生成") {
                                composer.send(question, store: store, keepDraft: true, resending: pending, retry: saved)
                            }.font(.subheadline).disabled(composer.running || composer.preparing)
                        }
                        if let pending, !pending.photos.isEmpty, !composer.hasDraft(id) {
                            Button("放回输入框") { composer.restore(pending) }.font(.subheadline)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 3)
            }
        }.font(.body)
    }

    private var inputBar: some View {
        let voiceMode = composer.voiceMode
        let hasInput = !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty
        let showSend = composer.running || (!voiceMode && hasInput)

        return VStack(spacing: 6) {
            if current?.hasKey != true {
                Button {
                    typing = false
                    modelsOpen = true
                } label: {
                    Label(current == nil ? "设置聊天模型" : "补充 API 密钥", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
            }
            if !photos.isEmpty {
                ChatPhotoStrip(store: store, session: id, ids: [], draft: photos, remove: { key in
                    composer.photos[id]?.removeAll { $0.id == key }
                }).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .bottom, spacing: 4) {
                Button(action: toggleVoiceMode) {
                    ZStack {
                        Image(systemName: "waveform")
                            .opacity(voiceMode ? 0 : 1)
                        Image(systemName: "keyboard")
                            .opacity(voiceMode ? 1 : 0)
                    }
                    .font(.system(size: 21))
                    .frame(width: 44, height: 44)
                }
                .accessibilityLabel(voiceMode ? "切换到键盘输入" : "切换到语音输入")

                ZStack {
                    TextField("和小屿聊聊…", text: draft, axis: .vertical)
                        .accessibilityIdentifier("chat.input")
                        .lineLimit(1...5)
                        .focused($typing)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .frame(maxHeight: voiceMode ? 44 : nil, alignment: .top)
                        .clipped()
                        .opacity(voiceMode ? 0 : 1)
                        .accessibilityHidden(voiceMode)

                    Text("长按输入语音")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(palette.soft, in: Capsule())
                        .contentShape(Rectangle())
                        .overlay(ContinuousLongPressSurface(
                            longPressEnabled: voiceMode,
                            isInteractive: voiceMode,
                            minimumPressDuration: 0.15,
                            onTap: { store.showToast("按住说话，松手结束") },
                            onLongPressBegin: { voice.beginHold(store: store) },
                            onCancelZoneChanged: { voice.setCancelZone($0) },
                            onLongPressEnd: { voice.finishHold(cancelled: $0, store: store) }
                        ))
                        .opacity(voiceMode ? 1 : 0)
                        .allowsHitTesting(voiceMode)
                        .accessibilityHidden(!voiceMode)
                }

                ChatPhotoButton(store: store, composer: composer, session: id).id(id)

                if showSend {
                    let enabled = !composer.preparing && current?.hasKey == true && loaded == id && !loadFailed
                    Button {
                        if composer.running { composer.stop() }
                        else { composer.send(draft.wrappedValue, store: store) }
                    } label: {
                        Image(systemName: composer.running ? "stop.fill" : "arrow.up")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(palette.onBrand)
                            .frame(width: 38, height: 38).background(composer.running || enabled ? palette.brand : palette.mute.opacity(0.35), in: Circle())
                            .frame(width: 44, height: 44)
                    }
                    .disabled(!composer.running && !enabled)
                    .accessibilityLabel(composer.running ? "停止回复" : "发送消息")
                    .accessibilityHint(!composer.running && current?.hasKey != true ? "请先设置聊天模型" : "")
                    .transition(.identity)
                }
            }
            .animation(nil, value: voiceMode)
            .animation(nil, value: showSend)
            .padding(4).background(palette.card, in: RoundedRectangle(cornerRadius: 27))
            .overlay(RoundedRectangle(cornerRadius: 27).stroke(typing && !voiceMode ? palette.brand.opacity(0.5) : palette.line))
        }.padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func toggleVoiceMode() {
        let toVoice = !composer.voiceMode
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            composer.voiceMode = toVoice
        }
        if toVoice {
            typing = false
            dismissKeyboard()
        }
    }

    private func goBack() {
        exitDragX = 0
        typing = false
        dismissKeyboard()
        store.leaveChat()
    }

    @MainActor private func openRecord(_ target: ChatRecordTarget) {
        guard !openingRecord else { return }
        openingRecord = true
        typing = false
        let session = id
        Task {
            defer { openingRecord = false }
            do {
                let route = try await store.runOnStorage { try ChatRecordRoute.resolve(target, in: $0) }
                guard store.isChatRoot, session == id else { return }
                switch route {
                case .page(let destination): store.push(destination, in: .chat)
                case .activity(let detail): activityDetail = detail
                case nil: store.showToast("记录已删除、尚未同步或不可访问")
                }
            } catch {
                if store.isChatRoot && session == id { store.showToast("无法打开记录，请稍后重试") }
            }
        }
    }

    @MainActor private func reload() async {
        let session = id
        loadFailed = false
        do {
            let (records, cards) = try await store.runOnStorage { app in
                let history = try app.chat.getHistory(sessionId: session)
                // A missing snapshot during sync should not hide an otherwise readable conversation.
                let links = try? app.agentTools.recordCards(for: app.chat.toolActivity(sessionId: session))
                return (history, links ?? [:])
            }
            guard !Task.isCancelled, session == id else { return }
            recordCards = cards
            history = records
            loaded = session
        } catch { if !Task.isCancelled { loadFailed = true } }
    }
}

private struct ChatModelsView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.models) { service in
                    Section(service.name) {
                        ForEach(service.models, id: \.self) { name in
                            Button {
                                Task {
                                    do { try await store.selectModel(id: service.id, model: name); dismiss() }
                                    catch { store.showToast("无法切换模型") }
                                }
                            } label: {
                                HStack {
                                    Text(name)
                                    Spacer()
                                    if !service.hasKey { Text("待填写密钥").font(.caption) }
                                    if name == service.selectedModel { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
                Section {
                    NavigationLink("聊天模型设置") {
                        LlmSettingsView(store: store).onAppear { detent = .large }
                    }
                    NavigationLink(store.pairedCredential == nil ? "配对电脑并导入" : "从已配对电脑导入") {
                        SyncAndPairingView(store: store).onAppear { detent = .large }
                    }
                    NavigationLink("语音转文字") {
                        VoiceSettingsView().onAppear { detent = .large }
                    }
                } footer: { Text("在此 iPhone 上选择，电脑端的默认模型不变。") }
            }
            .navigationTitle("聊天模型").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }.presentationDetents([.medium, .large], selection: $detent).tint(store.palette.brand)
    }
}
