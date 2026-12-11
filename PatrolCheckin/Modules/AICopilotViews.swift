import SwiftUI
import UIKit

// MARK: - 微信 / 系统通用分享弹窗（兼容 iOS 15–27）

struct AIShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - AI 模型与语音设置页

struct AISettingsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var config = AIConfigStore.shared
    @ObservedObject private var memoryStore = AIFaultMemoryStore.shared
    @ObservedObject private var historyStore = AIHistoryStore.shared

    @State private var showKey = false
    @State private var testing = false
    @State private var testStatus: (ok: Bool, text: String)? = nil
    @State private var showClearMemoryAlert = false
    @State private var showHistory = false

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "AI 随身厂长设置", back: {
                config.saveCurrent()
                dismiss()
            })

            Form {
                Section {
                    ForEach(AIProviderPreset.allCases) { preset in
                        Button {
                            Haptics.selection()
                            config.saveCurrent()
                            config.provider = preset
                            testStatus = nil
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: config.provider == preset ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(config.provider == preset ? C.bar : C.sub)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.title)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(C.text)
                                    Text(preset.badgeText)
                                        .font(.caption)
                                        .foregroundStyle(C.sub)
                                }
                                Spacer()
                                if !AIKeyVault.load(for: preset).isEmpty {
                                    Text("已配Key")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(C.okGreen)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(C.okGreen.opacity(0.12), in: Capsule())
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("选择大模型服务商（推荐使用通义千问或智谱，国内 4G 免梯且支持识图）")
                }

                Section {
                    HStack(spacing: 8) {
                        Group {
                            if showKey {
                                TextField("粘贴 API Key（sk-... / AIza...）", text: $config.apiKey)
                                    .autocapitalization(.none)
                                    .disableAutocorrection(true)
                            } else {
                                SecureField("粘贴 API Key（sk-... / AIza...）", text: $config.apiKey)
                            }
                        }
                        .font(.system(size: 14.5))
                        Button {
                            showKey.toggle()
                        } label: {
                            Image(systemName: showKey ? "eye.slash" : "eye")
                                .foregroundStyle(C.sub)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("接口地址 (Base URL)")
                                .font(.caption)
                                .foregroundStyle(C.sub)
                            Spacer()
                            if !config.provider.defaultBaseURL.isEmpty && config.baseURL != config.provider.defaultBaseURL {
                                Button("恢复默认") {
                                    config.resetBaseURLToDefault()
                                }
                                .font(.caption)
                                .foregroundStyle(C.bar)
                            }
                        }
                        TextField("https://.../v1", text: $config.baseURL)
                            .font(.system(size: 13.5))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("模型名称")
                                .font(.caption)
                                .foregroundStyle(C.sub)
                            Spacer()
                            Text(config.supportsVision ? "支持识图 + 文本" : "纯文本模型")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(config.supportsVision ? C.infoTeal : C.warnOrange)
                        }
                        TextField("输入模型 ID", text: $config.model)
                            .font(.system(size: 14.5, weight: .medium))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        if !config.provider.recommendedModels.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(config.provider.recommendedModels, id: \.self) { m in
                                        Button {
                                            Haptics.selection()
                                            config.model = m
                                            config.saveCurrent()
                                        } label: {
                                            Text(m)
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(config.effectiveModel == m ? .white : C.bar)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 5)
                                                .background(
                                                    config.effectiveModel == m ? C.bar : C.bar.opacity(0.10),
                                                    in: Capsule()
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            Haptics.selection()
                            config.saveCurrent()
                            Task { await runConnectivityTest() }
                        } label: {
                            HStack(spacing: 6) {
                                if testing {
                                    ProgressView().scaleEffect(0.85)
                                } else {
                                    Image(systemName: "bolt.horizontal.circle.fill")
                                }
                                Text(testing ? "正在测试连通性…" : "保存并一键测试连通性")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, minHeight: 38)
                        }
                        .adaptiveGlassButton(prominent: true, tint: C.bar)
                        .disabled(testing || config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let status = testStatus {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: status.ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(status.ok ? C.okGreen : C.dangerRed)
                            Text(status.text)
                                .font(.footnote)
                                .foregroundStyle(status.ok ? C.okGreen : C.dangerRed)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !config.apiKey.isEmpty {
                        Button("清除当前服务商密钥", role: .destructive) {
                            config.clearKey()
                            testStatus = nil
                        }
                    }
                } header: {
                    Text("密钥与接口（本地加密保存，不上传任何第三方服务器）")
                } footer: {
                    Text("获取途径：\(config.provider.keyHintURL)")
                }

                Section("语音助手与播报") {
                    Picker("语音识别与早报方言", selection: $config.dialect) {
                        ForEach(AIVoiceDialect.allCases) { d in
                            Text(d.title).tag(d)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: config.dialect) { _ in Haptics.selection() }
                }

                Section("本地 AI 资产") {
                    Button {
                        showHistory = true
                    } label: {
                        HStack {
                            Label("AI 历史诊断与早报归档", systemImage: "clock.arrow.circlepath")
                                .foregroundStyle(C.text)
                            Spacer()
                            Text("\(historyStore.entries.count) 条")
                                .font(.caption)
                                .foregroundStyle(C.sub)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    HStack {
                        Label("本厂 AI 故障记忆库", systemImage: "brain.head.profile")
                            .foregroundStyle(C.text)
                        Spacer()
                        Text("\(memoryStore.records.count) 条案例")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(C.sub)
                    }

                    if !memoryStore.records.isEmpty {
                        Button("清空本厂故障记忆库", role: .destructive) {
                            showClearMemoryAlert = true
                        }
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .onDisappear { config.saveCurrent() }
        .push(isPresented: $showHistory) {
            AIHistoryScreen()
        }
        .alert("清空故障记忆库", isPresented: $showClearMemoryAlert) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) { memoryStore.clearAll() }
        } message: {
            Text("清空后仅删除本地积累的 AI 历史维修案例索引，不影响平台原有工单数据。")
        }
    }

    private func runConnectivityTest() async {
        testing = true
        testStatus = nil
        defer { testing = false }
        let result = await config.testConnection()
        switch result {
        case .success(let ms):
            Haptics.success()
            testStatus = (true, "连接成功！响应耗时 \(ms) ms，当前模型：\(config.effectiveModel)")
        case .failure(let error):
            testStatus = (false, error.localizedDescription)
        }
    }
}

// MARK: - 本地 AI 历史诊断归档

struct AIHistoryScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = AIHistoryStore.shared
    @State private var query = ""
    @State private var shareText: String?

    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var filtered: [AIHistoryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return store.entries }
        return store.entries.filter {
            $0.plantName.localizedCaseInsensitiveContains(q)
                || $0.sceneTitle.localizedCaseInsensitiveContains(q)
                || $0.promptTitle.localizedCaseInsensitiveContains(q)
                || $0.answer.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "AI 诊断记录", back: { dismiss() })

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.footnote)
                    .foregroundStyle(C.sub)
                TextField("搜索厂区、交接班快报或诊断关键词", text: $query)
                    .font(.system(size: 14.5))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(C.sub)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if filtered.isEmpty {
                EmptyHint(text: query.isEmpty ? "暂无本地 AI 诊断记录" : "未找到匹配的 AI 记录")
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filtered) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Text(item.sceneTitle)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.bar)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(C.bar.opacity(0.11), in: Capsule())
                                    if !item.plantName.isEmpty {
                                        Text(item.plantName)
                                            .font(.caption)
                                            .foregroundStyle(C.sub)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(Self.fmt.string(from: item.createdAt))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(C.grayText)
                                }
                                if !item.promptTitle.isEmpty {
                                    Text(item.promptTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(C.text)
                                }
                                Text(item.answer)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(C.bodyText)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 10) {
                                    Button {
                                        UIPasteboard.general.string = item.answer
                                        Haptics.success()
                                    } label: {
                                        Label("复制", systemImage: "doc.on.doc")
                                            .font(.caption.weight(.medium))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button {
                                        shareText = item.answer
                                    } label: {
                                        Label("分享微信", systemImage: "square.and.arrow.up")
                                            .font(.caption.weight(.medium))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Spacer()

                                    Button(role: .destructive) {
                                        store.remove(id: item.id)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(C.dangerRed.opacity(0.8))
                                }
                            }
                            .padding(13)
                            .elevatedCard(cornerRadius: 13, shadowRadius: 4)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 20)
                }
                .softScrollEdges(.vertical)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
            if let shareText {
                AIShareSheet(items: [shareText])
            }
        }
    }
}

// MARK: - 通用多模块「AI 随身厂长」流式工作台 Sheet

struct AICopilotSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ObservedObject private var config = AIConfigStore.shared
    @StateObject private var voice = AIVoiceEngine()

    let context: AICopilotContext

    @State private var messages: [AIClient.Message] = []
    @State private var inputText = ""
    @State private var attachedPhotos: [UIImage] = []
    @State private var streaming = false
    @State private var streamTask: Task<Void, Never>? = nil
    @State private var errorMessage: String?
    @State private var showSettings = false
    @State private var sharePayload: String?
    @State private var copyToast = false
    @State private var matchedMemoryCount = 0
    @State private var didBootstrap = false
    @State private var scrollTick = 0
    @State private var lastScrollAt = Date.distantPast

    private enum PhotoPickMode: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }
    @State private var photoPickMode: PhotoPickMode?
    @State private var pendingCameraAction: AIQuickAction? = nil

    private var latestAssistantText: String {
        messages.last(where: { $0.role == "assistant" })?.text ?? ""
    }

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                headerBar

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            contextSummaryCard

                            if !config.isConfigured {
                                unconfiguredBanner
                            }

                            if !context.quickActions.isEmpty {
                                quickActionChips
                            }

                            if !context.offlinePreviewText.isEmpty && messages.isEmpty {
                                offlinePreviewCard
                            }

                            ForEach(messages) { msg in
                                messageBubble(msg)
                                    .id(msg.id)
                            }

                            if let errorMessage {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(C.dangerRed)
                                    Text(errorMessage)
                                        .font(.footnote)
                                        .foregroundStyle(C.dangerRed)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            if let voiceErr = voice.voiceError {
                                Text(voiceErr)
                                    .font(.caption)
                                    .foregroundStyle(C.warnOrange)
                                    .padding(.horizontal, 4)
                            }

                            if !messages.isEmpty {
                                Text(AIClient.safetyDisclaimer)
                                    .font(.caption2)
                                    .foregroundStyle(C.grayText)
                                    .padding(.horizontal, 4)
                            }

                            Color.clear.frame(height: 8).id("ai-bottom-anchor")
                        }
                        .padding(12)
                    }
                    .softScrollEdges(.vertical)
                    .dismissKeyboardOnDrag()
                    .onChange(of: scrollTick) { _ in
                        let now = Date()
                        if now.timeIntervalSince(lastScrollAt) >= 0.24 {
                            lastScrollAt = now
                            proxy.scrollTo("ai-bottom-anchor", anchor: .bottom)
                        }
                    }
                }

                if !latestAssistantText.isEmpty && !streaming {
                    actionToolbar
                }

                inputComposer
            }
            .background(C.bg.ignoresSafeArea(edges: .bottom))
            .hideSystemNavBar()
            .keyboardDoneToolbar()
            .push(isPresented: $showSettings) {
                AISettingsScreen()
            }
        }
        .sheet(item: $photoPickMode, onDismiss: {
            if let pending = pendingCameraAction {
                pendingCameraAction = nil
                if !attachedPhotos.isEmpty {
                    inputText = ""
                    runQuickAction(pending)
                }
            }
        }) { mode in
            CameraPicker(images: $attachedPhotos, useCamera: mode == .camera)
        }
        .sheet(isPresented: Binding(get: { sharePayload != nil }, set: { if !$0 { sharePayload = nil } })) {
            if let sharePayload {
                AIShareSheet(items: [sharePayload])
            }
        }
        .onAppear {
            guard !didBootstrap else { return }
            didBootstrap = true
            attachedPhotos = context.initialImages
            let mems = AIFaultMemoryStore.shared.relevantCases(
                unitId: context.unitId,
                query: context.sceneTitle + " " + String(context.structuredData.prefix(200)),
                limit: 3
            )
            matchedMemoryCount = mems.count
            if let idx = context.autoRunActionIndex,
               context.quickActions.indices.contains(idx),
               config.isConfigured {
                runQuickAction(context.quickActions[idx])
            }
        }
        .onDisappear {
            streamTask?.cancel()
            voice.stopListening()
            voice.stopSpeaking()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            HeaderGlassCircleButton(systemName: "xmark", accessibilityLabel: "关闭", fontSize: 15) {
                streamTask?.cancel()
                voice.stopListening()
                voice.stopSpeaking()
                dismiss()
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color(hex: 0x93C5FD))
                    Text(context.sceneTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(config.isConfigured ? "\(context.plantName) · \(config.effectiveModel)" : "\(context.plantName) · 未配置 AI 密钥")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
            }
            Spacer()

            Button {
                Haptics.selection()
                showSettings = true
            } label: {
                HeaderGlassPill {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption2.weight(.semibold))
                        Text("模型")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .frame(minHeight: 40)
            }
            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
        }
        .padding(.horizontal, 8)
        .frame(height: verticalSizeClass == .compact ? 44 : 52)
        .background(
            LinearGradient(
                colors: [Color(hex: 0x1D3B9E), Color(hex: 0x162454)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            ignoresSafeAreaEdges: .top
        )
    }

    private var contextSummaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(context.badgeText, systemImage: "cpu.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.bar)
                if matchedMemoryCount > 0 {
                    Text("已关联本厂 \(matchedMemoryCount) 条历史维修记忆")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.infoTeal)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(C.infoTeal.opacity(0.12), in: Capsule())
                }
                Spacer()
                if !attachedPhotos.isEmpty {
                    Text("已带 \(attachedPhotos.count) 张现场图")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(C.warnOrange)
                }
            }
            Text(String(context.structuredData.prefix(240)) + (context.structuredData.count > 240 ? "…" : ""))
                .font(.caption)
                .foregroundStyle(C.sub)
                .lineLimit(3)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 12, shadowRadius: 3)
    }

    private var unconfiguredBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill")
                    .foregroundStyle(C.warnOrange)
                Text("配置 API Key 即可解锁全套满血 AI 能力")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
            }
            Text("支持阿里云百炼（通义千问，国内 4G 免梯且看图强）、智谱 GLM、Google Gemini（支持中转）与 DeepSeek。密钥仅加密存于你的本机。")
                .font(.caption)
                .foregroundStyle(C.sub)
            Button {
                Haptics.selection()
                showSettings = true
            } label: {
                Label("立即配置模型密钥", systemImage: "arrow.right.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .adaptiveGlassButton(prominent: true, tint: C.bar)
        }
        .padding(12)
        .elevatedCard(cornerRadius: 13, borderColor: C.warnOrange.opacity(0.35), borderWidth: 1, shadowRadius: 4)
    }

    private var quickActionChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("一键水务实战指令")
                .font(.caption.weight(.semibold))
                .foregroundStyle(C.sub)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(context.quickActions) { action in
                        Button {
                            Haptics.selection()
                            if action.prefersCameraPhoto && attachedPhotos.isEmpty {
                                pendingCameraAction = action
                                inputText = action.prompt
                                photoPickMode = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .library
                            } else {
                                runQuickAction(action)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: action.icon)
                                    .font(.caption.weight(.semibold))
                                Text(action.title)
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(C.bar)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(C.bar.opacity(0.10), in: Capsule())
                            .overlay(Capsule().strokeBorder(C.bar.opacity(0.22), lineWidth: 0.6))
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                        .disabled(streaming)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var offlinePreviewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("本机实时规则速览（零流量即时生成）", systemImage: "bolt.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(C.infoTeal)
            Text(context.offlinePreviewText)
                .font(.system(size: 13.5))
                .foregroundStyle(C.bodyText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 12, shadowRadius: 3)
    }

    private func messageBubble(_ msg: AIClient.Message) -> some View {
        let isUser = msg.role == "user"
        return HStack {
            if isUser { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: isUser ? "person.fill" : "sparkles")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(isUser ? .white.opacity(0.9) : C.bar)
                    Text(isUser ? "现场提问" : "AI 随身厂长")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isUser ? .white.opacity(0.9) : C.bar)
                    if msg.imageCount > 0 {
                        Text("· 含 \(msg.imageCount) 张图")
                            .font(.caption2)
                            .foregroundStyle(isUser ? .white.opacity(0.8) : C.sub)
                    }
                }
                Text(msg.text.isEmpty && streaming && !isUser ? "正在结合厂区实测数据推演中…" : msg.text)
                    .font(.system(size: 14.5))
                    .foregroundStyle(isUser ? .white : C.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .background(
                isUser
                    ? AnyShapeStyle(LinearGradient(colors: [C.bar, Color(hex: 0x3B82F6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    : AnyShapeStyle(C.surface),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isUser ? Color.clear : C.cardHairline, lineWidth: 0.6)
            )
            if !isUser { Spacer(minLength: 16) }
        }
    }

    private var actionToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let applyTitle = context.applyButtonTitle, let onApply = context.onApplyResult {
                    Button {
                        Haptics.success()
                        onApply(latestAssistantText)
                        dismiss()
                    } label: {
                        Label(applyTitle, systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(C.okGreen, in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                }

                if let onFault = context.onCreateFaultReport {
                    Button {
                        Haptics.selection()
                        let img = attachedPhotos.first
                        let text = latestAssistantText
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                            onFault(text, img)
                        }
                    } label: {
                        Label("带图转异常上报", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(C.warnOrange, in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                }

                Button {
                    if voice.isSpeaking {
                        voice.stopSpeaking()
                    } else {
                        voice.speak(latestAssistantText, dialect: config.dialect)
                    }
                } label: {
                    Label(voice.isSpeaking ? "停止播报" : "语音播报", systemImage: voice.isSpeaking ? "stop.circle.fill" : "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(voice.isSpeaking ? C.dangerRed : C.bar)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background((voice.isSpeaking ? C.dangerRed : C.bar).opacity(0.11), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    UIPasteboard.general.string = latestAssistantText
                    Haptics.success()
                    copyToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copyToast = false }
                } label: {
                    Label(copyToast ? "已复制 ✓" : "复制发微信", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.text)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(C.cardBg, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    sharePayload = latestAssistantText
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.text)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(C.cardBg, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(C.surface)
        .overlay(alignment: .top) { Divider() }
    }

    private var inputComposer: some View {
        VStack(spacing: 6) {
            if !attachedPhotos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachedPhotos.indices, id: \.self) { idx in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: attachedPhotos[idx])
                                    .resizable().scaledToFill()
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Button {
                                    if attachedPhotos.indices.contains(idx) { attachedPhotos.remove(at: idx) }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 16))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.black.opacity(0.7))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }
                            .padding(.top, 4)
                            .padding(.trailing, 4)
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }

            HStack(spacing: 8) {
                Menu {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { photoPickMode = .camera } label: {
                            Label("现场拍照（泡沫/污泥/气检仪/设备）", systemImage: "camera")
                        }
                    }
                    Button { photoPickMode = .library } label: {
                        Label("从相册选图", systemImage: "photo.on.rectangle")
                    }
                } label: {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(C.bar)
                        .frame(width: 36, height: 36)
                        .background(C.bar.opacity(0.11), in: Circle())
                }

                Button {
                    Haptics.light()
                    voice.startListening(dialect: config.dialect) { text in
                        inputText = text
                    }
                } label: {
                    Image(systemName: voice.isListening ? "waveform.circle.fill" : "mic.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(voice.isListening ? .white : C.bar)
                        .frame(width: 36, height: 36)
                        .background(voice.isListening ? C.dangerRed : C.bar.opacity(0.11), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voice.isListening ? "停止语音输入" : "语音提问")

                TextField(voice.isListening ? "正在听你说（\(config.dialect.title)）…" : "输入问题或点击上方快捷指令…", text: $inputText)
                    .font(.system(size: 14.5))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .adaptiveSearchField()
                    .submitLabel(.send)
                    .onSubmit { sendCurrentInput() }

                if streaming {
                    Button {
                        streamTask?.cancel()
                        streaming = false
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(C.dangerRed, in: Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        sendCurrentInput()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(
                                inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachedPhotos.isEmpty
                                    ? Color.gray.opacity(0.4) : C.bar,
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachedPhotos.isEmpty)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(C.surface)
        .overlay(alignment: .top) { Divider() }
    }

    private func runQuickAction(_ action: AIQuickAction) {
        sendPrompt(displayTitle: action.title, instruction: action.prompt, autoSpeak: action.autoSpeak)
    }

    private func sendCurrentInput() {
        voice.stopListening()
        let q = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty || !attachedPhotos.isEmpty else { return }
        let effectivePrompt = q.isEmpty ? "请结合现场照片和当前厂区数据给出专业诊断、根因判断和处置建议。" : q
        inputText = ""
        sendPrompt(displayTitle: q.isEmpty ? "现场拍照诊断" : q, instruction: effectivePrompt, autoSpeak: false)
    }

    private func sendPrompt(displayTitle: String, instruction: String, autoSpeak: Bool) {
        guard config.isConfigured else {
            showSettings = true
            return
        }
        streamTask?.cancel()
        errorMessage = nil

        let photosToSend = attachedPhotos
        let historySnapshot = messages
        let userMsg = AIClient.Message(role: "user", text: displayTitle, imageCount: photosToSend.count)
        let assistantID = UUID()
        let assistantPlaceholder = AIClient.Message(id: assistantID, role: "assistant", text: "")
        messages.append(userMsg)
        messages.append(assistantPlaceholder)
        streaming = true

        // Inject plant context & local fault memory on the first turn or alongside user instruction
        let memoryCases = AIFaultMemoryStore.shared.relevantCases(
            unitId: context.unitId,
            query: instruction + " " + context.sceneTitle + " " + String(context.structuredData.prefix(160)),
            limit: 3
        )
        matchedMemoryCount = memoryCases.count
        var fullUserPrompt = """
【当前现场上下文】
\(context.structuredData)
"""
        if !memoryCases.isEmpty {
            let memLines = memoryCases.enumerated().map { idx, c in
                "\(idx + 1). [\(c.recordedAt)] \(c.equipmentName.isEmpty ? c.sectionName : c.equipmentName)：\(c.symptom)" + (c.resolution.isEmpty ? "" : " → 当时处置：\(c.resolution)")
            }.joined(separator: "\n")
            fullUserPrompt += "\n\n【本厂历史同类故障记忆（如高度相关请主动引用提醒）】\n\(memLines)"
        }
        fullUserPrompt += "\n\n【现场指令】\n\(instruction)"

        let modelUsed = config.effectiveModel
        let dialect = config.dialect
        let plant = context.plantName
        let scene = context.sceneTitle

        streamTask = Task {
            var pendingBuffer = ""
            var lastFlush = Date()
            do {
                let fullAnswer = try await AIClient.streamChat(
                    history: historySnapshot,
                    userText: fullUserPrompt,
                    images: photosToSend
                ) { chunk in
                    pendingBuffer += chunk
                    let now = Date()
                    if now.timeIntervalSince(lastFlush) >= 0.055 || pendingBuffer.count >= 24 {
                        let flush = pendingBuffer
                        pendingBuffer = ""
                        lastFlush = now
                        if let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                            messages[idx].text += flush
                        }
                        scrollTick += 1
                    }
                }
                if !pendingBuffer.isEmpty, let idx = messages.firstIndex(where: { $0.id == assistantID }) {
                    messages[idx].text += pendingBuffer
                    pendingBuffer = ""
                }
                try Task.checkCancellation()
                streaming = false
                scrollTick += 1
                let finalReply = fullAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !finalReply.isEmpty {
                    AIHistoryStore.shared.save(
                        plantName: plant,
                        sceneTitle: scene,
                        promptTitle: displayTitle,
                        answer: finalReply,
                        modelUsed: modelUsed
                    )
                    if autoSpeak {
                        voice.speak(finalReply, dialect: dialect)
                    }
                }
            } catch is CancellationError {
                streaming = false
            } catch {
                streaming = false
                errorMessage = error.localizedDescription
                if let idx = messages.firstIndex(where: { $0.id == assistantID }), messages[idx].text.isEmpty {
                    messages.remove(at: idx)
                }
            }
        }
    }
}

// MARK: - 视觉王炸 #2：钢铁侠 HUD · AI 视觉极光扫描标注

struct IronManHUDScanView: View {
    struct HUDTag: Identifiable, Equatable {
        let id: String
        let severity: Severity
        let title: String
        let detail: String

        enum Severity {
            case normal, warning, critical
            var color: Color {
                switch self {
                case .normal:   return Color(hex: 0x34D399)
                case .warning:  return Color(hex: 0xFBBF24)
                case .critical: return Color(hex: 0xF87171)
                }
            }
            var label: String {
                switch self {
                case .normal:   return "正常"
                case .warning:  return "关注"
                case .critical: return "高危"
                }
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var config = AIConfigStore.shared

    let image: UIImage
    let unitId: String
    let plantName: String
    let sourceTitle: String
    let contextHint: String
    let onApplyFaultReport: ((String, UIImage) -> Void)?

    @State private var scanning = false
    @State private var answer = ""
    @State private var parsedTags: [HUDTag] = []
    @State private var error: String?
    @State private var scanTask: Task<Void, Never>?
    @State private var showSettings = false
    @State private var shareText: String?

    var body: some View {
        StackNavigation {
            GeometryReader { screenGeo in
            ZStack {
                Color(hex: 0x060B16).ignoresSafeArea()

                VStack(spacing: 0) {
                    hudTopBar

                    // 顶部自适应极光扫描视窗（兼容 4.7" SE 至 6.9" Pro Max 及横竖屏）
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: min(260, max(140, screenGeo.size.height * 0.34)))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                hudReticleOverlay
                            }
                            .overlay {
                                if scanning {
                                    AuroraLaserSweepOverlay()
                                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                            }
                            .overlay(alignment: .bottomLeading) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(scanning ? Color(hex: 0x38BDF8) : (error == nil ? Color(hex: 0x34D399) : Color(hex: 0xF87171)))
                                        .frame(width: 7, height: 7)
                                    Text(scanning ? "AI 极光视觉扫描中 · 识别工艺与设备状态…" : (error == nil ? "HUD 扫描分析完成" : "扫描中断"))
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .liquidGlassMedia(in: Capsule(), interactive: false)
                                .padding(10)
                            }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    // HUD 标注卡 + 完整结论
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if !config.isConfigured {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("配置支持识图的大模型（通义千问 qwen-vl-plus / 智谱 glm-4v-flash / Gemini）后即可启用极光 AI 画面扫描")
                                        .font(.footnote)
                                        .foregroundStyle(.white.opacity(0.86))
                                    Button {
                                        showSettings = true
                                    } label: {
                                        Label("去配置 AI 模型密钥", systemImage: "key.fill")
                                            .font(.subheadline.weight(.semibold))
                                            .frame(maxWidth: .infinity, minHeight: 36)
                                    }
                                    .adaptiveGlassButton(prominent: true, tint: Color(hex: 0x0EA5E9))
                                }
                                .padding(12)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }

                            if !parsedTags.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(parsedTags) { tag in
                                        HStack(alignment: .top, spacing: 10) {
                                            Text(tag.severity.label)
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.black)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 3)
                                                .background(tag.severity.color, in: Capsule())
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(tag.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                if !tag.detail.isEmpty {
                                                    Text(tag.detail)
                                                        .font(.caption)
                                                        .foregroundStyle(.white.opacity(0.82))
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(11)
                                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(tag.severity.color.opacity(0.45), lineWidth: 0.9)
                                        )
                                    }
                                }
                            }

                            if let error {
                                Text(error)
                                    .font(.footnote)
                                    .foregroundStyle(Color(hex: 0xFCA5A5))
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                            }

                            if !answer.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label("AI 详细诊断报告", systemImage: "doc.text.magnifyingglass")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color(hex: 0x38BDF8))
                                    Text(answer)
                                        .font(.system(size: 14))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Color(hex: 0x38BDF8).opacity(0.22), lineWidth: 0.6)
                                )
                            } else if scanning {
                                HStack(spacing: 8) {
                                    ProgressView().tint(Color(hex: 0x38BDF8))
                                    Text("正在逐像素识别液面泡沫、泥色、渗漏、设备与安全隐患…")
                                        .font(.footnote)
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                                .padding(.vertical, 14)
                            }
                        }
                        .padding(12)
                    }

                    hudBottomActions
                }
            }
            }
            .preferredColorScheme(.dark)
            .hideSystemNavBar()
            .push(isPresented: $showSettings) {
                AISettingsScreen()
            }
        }
        .sheet(isPresented: Binding(get: { shareText != nil }, set: { if !$0 { shareText = nil } })) {
            if let shareText {
                AIShareSheet(items: [shareText, image])
            }
        }
        .onAppear {
            if config.isConfigured && answer.isEmpty && !scanning {
                startScan()
            }
        }
        .onDisappear { scanTask?.cancel() }
    }

    private var hudTopBar: some View {
        HStack(spacing: 10) {
            HeaderGlassCircleButton(systemName: "xmark", accessibilityLabel: "关闭扫描", fontSize: 15) {
                scanTask?.cancel()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("AI 视觉极光扫描 · HUD")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(Color(hex: 0x7DD3FC))
                Text("\(plantName) · \(sourceTitle)")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Haptics.selection()
                if config.isConfigured { startScan() } else { showSettings = true }
            } label: {
                HeaderGlassPill {
                    Label(scanning ? "扫描中" : "重扫", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .frame(minHeight: 40)
            }
            .buttonStyle(.plain)
            .disabled(scanning)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private var hudReticleOverlay: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let len: CGFloat = 20
            Path { p in
                // Top-left
                p.move(to: CGPoint(x: 12, y: 12 + len)); p.addLine(to: CGPoint(x: 12, y: 12)); p.addLine(to: CGPoint(x: 12 + len, y: 12))
                // Top-right
                p.move(to: CGPoint(x: w - 12 - len, y: 12)); p.addLine(to: CGPoint(x: w - 12, y: 12)); p.addLine(to: CGPoint(x: w - 12, y: 12 + len))
                // Bottom-left
                p.move(to: CGPoint(x: 12, y: h - 12 - len)); p.addLine(to: CGPoint(x: 12, y: h - 12)); p.addLine(to: CGPoint(x: 12 + len, y: h - 12))
                // Bottom-right
                p.move(to: CGPoint(x: w - 12 - len, y: h - 12)); p.addLine(to: CGPoint(x: w - 12, y: h - 12)); p.addLine(to: CGPoint(x: w - 12, y: h - 12 - len))
            }
            .stroke(Color(hex: 0x38BDF8).opacity(0.88), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
        .allowsHitTesting(false)
    }

    private var hudBottomActions: some View {
        HStack(spacing: 10) {
            if let onApply = onApplyFaultReport {
                Button {
                    Haptics.success()
                    let reportBody = answer.isEmpty ? "【\(sourceTitle)】现场画面异常，请及时核查。" : answer
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                        onApply(reportBody, image)
                    }
                } label: {
                    Label("一键带图转异常上报", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(
                            LinearGradient(colors: [Color(hex: 0xF59E0B), Color(hex: 0xEA580C)], startPoint: .leading, endPoint: .trailing),
                            in: Capsule()
                        )
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            }

            Button {
                UIPasteboard.general.string = answer
                Haptics.success()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(answer.isEmpty)

            Button {
                shareText = answer
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(answer.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(hex: 0x0B1222))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.6) }
    }

    private func startScan() {
        scanTask?.cancel()
        scanning = true
        answer = ""
        parsedTags = []
        error = nil

        let mems = AIFaultMemoryStore.shared.relevantCases(unitId: unitId, query: sourceTitle + " " + contextHint, limit: 2)
        let memBlock = mems.isEmpty ? "" : "\n【本厂历史同类案例】\n" + mems.map { "\($0.equipmentName)：\($0.symptom) → \($0.resolution)" }.joined(separator: "\n")
        let prompt = """
请对这张水务现场画面（厂区：\(plantName)，点位：\(sourceTitle)，补充说明：\(contextHint)）进行工业视觉巡检扫描。\(memBlock)

请严格先输出 2~3 条简短 HUD 标注行（每行格式为 `[级别] 标题：一句说明`，级别只能是 正常 / 关注 / 高危），然后空一行给出【异常描述草稿】（可直接填入工单，80字以内）与【现场排查建议】。
重点检查：
1. 池面浮渣、异常泡沫（棕褐色/白色粘稠/发黑）、出水浑浊或跑泥；
2. 设备跑冒滴漏、液位溢流、管网破损、阀门/仪表异常；
3. 人员安全（是否佩戴安全帽、防坠护栏、夜间照明或异常闯入）。
"""

        let modelUsed = config.effectiveModel
        scanTask = Task {
            var pendingBuffer = ""
            var lastFlush = Date()
            do {
                let full = try await AIClient.streamChat(userText: prompt, images: [image], maxTokens: 1200) { chunk in
                    pendingBuffer += chunk
                    let now = Date()
                    if now.timeIntervalSince(lastFlush) >= 0.065 || pendingBuffer.contains("\n") || pendingBuffer.count >= 28 {
                        let flush = pendingBuffer
                        let hasNewline = flush.contains("\n")
                        pendingBuffer = ""
                        lastFlush = now
                        answer += flush
                        if hasNewline {
                            let nextTags = Self.parseHUDTags(from: answer)
                            if nextTags != parsedTags { parsedTags = nextTags }
                        }
                    }
                }
                if !pendingBuffer.isEmpty {
                    answer += pendingBuffer
                    pendingBuffer = ""
                }
                try Task.checkCancellation()
                scanning = false
                let finalTags = Self.parseHUDTags(from: full)
                if finalTags != parsedTags { parsedTags = finalTags }
                AIHistoryStore.shared.save(
                    plantName: plantName,
                    sceneTitle: "HUD 视觉扫描",
                    promptTitle: sourceTitle,
                    answer: full,
                    modelUsed: modelUsed
                )
            } catch is CancellationError {
                scanning = false
            } catch {
                scanning = false
                self.error = error.localizedDescription
            }
        }
    }

    nonisolated static func parseHUDTags(from text: String) -> [HUDTag] {
        var out: [HUDTag] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("[") || line.hasPrefix("【") else { continue }
            let severity: HUDTag.Severity?
            if line.contains("高危") || line.contains("严重") { severity = .critical }
            else if line.contains("关注") || line.contains("警告") || line.contains("异常") { severity = .warning }
            else if line.contains("正常") { severity = .normal }
            else { severity = nil }
            guard let sev = severity else { continue }
            if let closeIdx = line.firstIndex(where: { $0 == "]" || $0 == "】" }) {
                let rest = String(line[line.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
                guard !rest.isEmpty else { continue }
                let parts = rest.split(separator: "：", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    out.append(HUDTag(id: "\(out.count)-\(parts[0])", severity: sev, title: parts[0], detail: parts[1]))
                } else {
                    let colonParts = rest.split(separator: ":", maxSplits: 1).map(String.init)
                    if colonParts.count == 2 {
                        out.append(HUDTag(id: "\(out.count)-\(colonParts[0])", severity: sev, title: colonParts[0], detail: colonParts[1]))
                    } else {
                        out.append(HUDTag(id: "\(out.count)-\(rest)", severity: sev, title: rest, detail: ""))
                    }
                }
            }
            if out.count >= 4 { break }
        }
        return out
    }
}

/// 120Hz 极光扫描激光动效（纯 CoreAnimation GPU 驱动，零 SwiftUI 逐帧重排）
private struct AuroraLaserSweepOverlay: View {
    @State private var sweepDown = false

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - 4)
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [
                        Color(hex: 0x06B6D4).opacity(0.0),
                        Color(hex: 0x38BDF8).opacity(0.28),
                        Color(hex: 0x818CF8).opacity(0.55),
                        Color(hex: 0x38BDF8).opacity(0.0)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 58)
                .overlay(alignment: .center) {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [.clear, Color(hex: 0x38BDF8), Color.white, Color(hex: 0x38BDF8), .clear],
                                startPoint: .leading, endPoint: .trailing
                            )
                        )
                        .frame(height: 2)
                }
            }
            .offset(y: sweepDown ? travel - 29 : -29)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.7).repeatForever(autoreverses: true)) {
                    sweepDown = true
                }
            }
        }
        .allowsHitTesting(false)
    }
}
