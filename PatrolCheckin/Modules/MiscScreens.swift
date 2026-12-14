import CommonCrypto
import SwiftUI

// MARK: - 修改密码

struct ChangePasswordScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    private enum Field { case old, new, confirm }

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var confirmPwd = ""
    @State private var showPasswords = false
    @State private var busy = false
    @State private var message: String?
    @State private var ok = false
    @FocusState private var focused: Field?

    private var passwordCriteria: [(label: String, met: Bool)] {
        let scalars = Array(newPwd.unicodeScalars)
        let asciiOnly = !newPwd.isEmpty && scalars.allSatisfy { !$0.properties.isWhitespace && $0.isASCII && $0.value >= 0x21 && $0.value <= 0x7E }
        let lenOK = (8...20).contains(newPwd.count) && asciiOnly
        let upperOK = asciiOnly && scalars.contains { (0x41...0x5A).contains($0.value) }
        let lowerOK = asciiOnly && scalars.contains { (0x61...0x7A).contains($0.value) }
        let digitOK = asciiOnly && scalars.contains { (0x30...0x39).contains($0.value) }
        let symbolOK = asciiOnly && scalars.contains {
            !(0x41...0x5A).contains($0.value) && !(0x61...0x7A).contains($0.value) && !(0x30...0x39).contains($0.value)
        }
        return [
            ("8–20位", lenOK),
            ("大写", upperOK),
            ("小写", lowerOK),
            ("数字", digitOK),
            ("符号", symbolOK)
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "修改密码", back: { if !busy { dismiss() } })
            Form {
                Section(header: Text("原密码")) {
                    HStack(spacing: 8) {
                        passwordField("请输入原密码", text: $oldPwd, field: .old, contentType: .password, submit: .next) {
                            focused = .new
                        }
                        Button {
                            Haptics.selection()
                            let previousFocus = focused
                            showPasswords.toggle()
                            if let previousFocus {
                                DispatchQueue.main.async { focused = previousFocus }
                            }
                        } label: {
                            Image(systemName: showPasswords ? "eye.slash" : "eye")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPasswords ? "隐藏密码" : "显示密码")
                    }
                }
                .listRowBackground(C.surface)

                Section(header: Text("新密码"), footer: Text("8–20 位，须同时包含大写字母、小写字母、数字和特殊符号。")) {
                    passwordField("请输入新密码", text: $newPwd, field: .new, contentType: .newPassword, submit: .next) {
                        focused = .confirm
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(passwordCriteria, id: \.label) { item in
                                HStack(spacing: 3) {
                                    Image(systemName: item.met ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(item.label)
                                        .font(.caption2.weight(.medium))
                                }
                                .foregroundColor(item.met ? C.okGreen : C.sub)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background((item.met ? C.okGreen : C.sub).opacity(0.11), in: Capsule())
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    passwordField("请再次输入新密码", text: $confirmPwd, field: .confirm, contentType: .newPassword, submit: .done) {
                        focused = nil
                    }
                    if !confirmPwd.isEmpty && newPwd != confirmPwd {
                        Label("两次输入的新密码不一致", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(C.dangerRed)
                    }
                }
                .listRowBackground(C.surface)
            }
            .disabled(busy)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .onChange(of: oldPwd) { _ in if message != nil && !ok { message = nil } }
            .onChange(of: newPwd) { _ in if message != nil && !ok { message = nil } }
            .onChange(of: confirmPwd) { _ in if message != nil && !ok { message = nil } }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                WorkOrderSubmitBar(
                    title: ok ? "修改成功" : "确认修改",
                    busy: busy,
                    busyTitle: "修改中…",
                    disabled: busy || ok || oldPwd.isEmpty || newPwd.isEmpty || confirmPwd.isEmpty || newPwd != confirmPwd,
                    notice: message,
                    noticeIsError: !ok
                ) {
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .navigationPopGuard(disableEdgePop: busy || !oldPwd.isEmpty || !newPwd.isEmpty || !confirmPwd.isEmpty)
    }

    @ViewBuilder
    private func passwordField(_ placeholder: String,
                               text: Binding<String>,
                               field: Field,
                               contentType: UITextContentType,
                               submit: SubmitLabel,
                               onSubmit: @escaping () -> Void) -> some View {
        if showPasswords {
            TextField(placeholder, text: text)
                .textContentType(contentType)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: field)
                .submitLabel(submit)
                .onSubmit(onSubmit)
        } else {
            SecureField(placeholder, text: text)
                .textContentType(contentType)
                .focused($focused, equals: field)
                .submitLabel(submit)
                .onSubmit(onSubmit)
        }
    }

    static func isValidPassword(_ password: String) -> Bool {
        guard (8...20).contains(password.count) else { return false }
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasSymbol = false
        for scalar in password.unicodeScalars {
            if scalar.properties.isWhitespace || !scalar.isASCII || scalar.value < 0x21 || scalar.value > 0x7E {
                return false
            }
            switch scalar.value {
            case 0x41...0x5A: hasUpper = true
            case 0x61...0x7A: hasLower = true
            case 0x30...0x39: hasDigit = true
            default: hasSymbol = true
            }
        }
        return hasUpper && hasLower && hasDigit && hasSymbol
    }

    private static func encryptPassword(_ plaintext: String) -> String? {
        let keyData = Data("#.?698m9TnCb1*aZ".utf8)
        let inputData = Data(plaintext.utf8)
        let bufferSize = inputData.count + kCCBlockSizeAES128
        var buffer = Data(count: bufferSize)
        var numBytesEncrypted: size_t = 0
        let status = buffer.withUnsafeMutableBytes { outPtr in
            inputData.withUnsafeBytes { inPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress, inputData.count,
                        outPtr.baseAddress, bufferSize,
                        &numBytesEncrypted
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        buffer.removeSubrange(numBytesEncrypted..<buffer.count)
        return buffer.base64EncodedString()
    }

    private func submit() async {
        guard !busy else { return }
        focused = nil
        guard newPwd == confirmPwd else {
            Haptics.warning()
            message = "两次密码不一致"
            return
        }
        guard Self.isValidPassword(newPwd) else {
            Haptics.warning()
            message = "新密码须为 8–20 位，且同时包含大写字母、小写字母、数字和符号"
            return
        }
        guard let encOld = Self.encryptPassword(oldPwd),
              let encNew = Self.encryptPassword(newPwd),
              let encConfirm = Self.encryptPassword(confirmPwd) else {
            Haptics.error()
            message = "密码加密失败"
            return
        }
        let replacement = newPwd
        busy = true
        message = nil
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Base/user/saveChangePassword.do",
                ["oldPassword": encOld, "newPassword": encNew, "comfirmPassword": encConfirm])
            let success = Net.isOK(raw)
            ok = success
            if success {
                Haptics.success()
                app.passwordDidChange(replacement)
                oldPwd = ""
                newPwd = ""
                confirmPwd = ""
                app.show("密码已修改")
                busy = false
                dismiss()
                return
            }
            Haptics.error()
            message = Net.message(raw, fallback: "密码修改失败")
        } catch {
            Haptics.error()
            message = error.localizedDescription
        }
        busy = false
    }
}

struct AboutScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "运营管理"
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"

    private struct FeatureItem: Identifiable {
        var id: String { title }
        let icon: String
        let color: Color
        let title: String
        let detail: String
    }

    private struct TipItem: Identifiable {
        var id: String { title }
        let icon: String
        let title: String
        let detail: String
    }

    private let features: [FeatureItem] = [
        FeatureItem(icon: "checkmark.seal.fill", color: PlantReadingIcon.PaletteToken.indigo.color,
                    title: "巡检打卡", detail: "查看日常与临时巡检任务，支持现场定位打卡、设备巡检记录、图片补充及任务备注。"),
        FeatureItem(icon: "video.fill", color: PlantReadingIcon.PaletteToken.ocean.color,
                    title: "视频监控", detail: "支持厂区摄像头实时预览与历史录像回放，内置拉伸全屏、双指缩放平移、快进倍速与一键截图。"),
        FeatureItem(icon: "waveform.path.ecg", color: PlantReadingIcon.PaletteToken.teal.color,
                    title: "生产监视", detail: "实时查看各厂区水质、水量、仪表与设备运行指标，点击测点可追溯历史趋势曲线。"),
        FeatureItem(icon: "wrench.and.screwdriver.fill", color: PlantReadingIcon.PaletteToken.amber.color,
                    title: "异常与工单", detail: "现场异常一键上报并生成缺陷，支持维修/保养工单审批、备件登记与附件即时预览。"),
        FeatureItem(icon: "arrow.triangle.branch", color: PlantReadingIcon.PaletteToken.violet.color,
                    title: "调度管理", detail: "随时发起和审核生产调度申请，完整记录审批节点与现场照片凭证。"),
        FeatureItem(icon: "bell.badge.fill", color: PlantReadingIcon.PaletteToken.coral.color,
                    title: "报警与知识库", detail: "按时段与级别检索、确认历史报警，随时查阅工艺文档、操作规程与设备档案。")
    ]

    private let tips: [TipItem] = [
        TipItem(icon: "hand.draw", title: "流畅手势", detail: "任意子页面均支持从屏幕左边缘右滑返回；监控画面支持双指捏合、双击放大与单指拖动。"),
        TipItem(icon: "arrow.clockwise", title: "下拉刷新", detail: "首页、巡检任务、工单、报警与监控列表均支持下拉获取最新厂区数据。"),
        TipItem(icon: "lock.shield", title: "状态保持", detail: "切换后台后自动保持登录与当前厂区状态，并在返回前台时自动同步最新任务。")
    ]

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "关于软件", back: { dismiss() })
            ScrollView {
                VStack(spacing: 18) {
                    let heroLogo = Image("moudle_ipatrol_logo")
                        .resizable()
                        .scaledToFill()
                        .frame(width: 78, height: 78)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(C.cardHairline, lineWidth: 0.7)
                        )
                        .accessibilityHidden(true)

                    Group {
                        if verticalSizeClass == .compact {
                            HStack(spacing: 16) {
                                heroLogo
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(displayName)
                                        .font(.title2.weight(.semibold))
                                        .accessibilityAddTraits(.isHeader)
                                    Text("智慧水务 · 厂区运营与巡检移动平台")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .multilineTextAlignment(.leading)
                        } else {
                            VStack(spacing: 10) {
                                heroLogo
                                Text(displayName)
                                    .font(.title2.weight(.semibold))
                                    .accessibilityAddTraits(.isHeader)
                                Text("智慧水务 · 厂区运营与巡检移动平台")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .multilineTextAlignment(.center)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, verticalSizeClass == .compact ? 14 : 24)
                    .padding(.horizontal, 16)
                    .background {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(LinearGradient(
                                colors: [C.bar.opacity(0.13), C.bar.opacity(0.03)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ))
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        Label("核心功能", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        ForEach(Array(features.enumerated()), id: \.element.id) { index, item in
                            HStack(alignment: .top, spacing: 12) {
                                AdaptiveIconBadge(content: .symbol(item.icon), accent: item.color, size: 34)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(item.detail)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if index < features.count - 1 {
                                Divider().padding(.leading, 46)
                            }
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5)

                    VStack(alignment: .leading, spacing: 11) {
                        Label("使用技巧", systemImage: "lightbulb.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        ForEach(Array(tips.enumerated()), id: \.element.id) { index, tip in
                            HStack(alignment: .top, spacing: 10) {
                                AdaptiveIconBadge(
                                    content: .symbol(tip.icon),
                                    accent: C.bar,
                                    size: 28,
                                    cornerRatio: 0.28
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tip.title)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(tip.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if index < tips.count - 1 {
                                Divider().padding(.leading, 38)
                            }
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5)

                    VStack(spacing: 4) {
                        Text("专注一线水务运维，让巡检、监控与工单协同更高效")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("当前版本 \(version)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }
}

// MARK: - 知识库分类树

struct KnowledgeTreeScreen: View {
    private struct CategoryNode: Identifiable {
        let id: String
        let name: String
        let depth: Int
    }

    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var types: [CategoryNode] = []
    @State private var selectedType: CategoryNode?
    @State private var loading = false
    @State private var hasLoaded = false
    @State private var loadRequestID = UUID()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "知识库", back: { dismiss() })
            Group {
                if loading && !hasLoaded && types.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if types.isEmpty && (!hasLoaded || error != nil) {
                    EmptyHint(
                        text: error ?? "暂无知识分类",
                        systemImage: error != nil ? "exclamationmark.triangle" : "books.vertical",
                        isError: error != nil,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if let error {
                            Section {
                                HStack(spacing: 8) {
                                    Text(error).font(.footnote).foregroundColor(C.dangerRed)
                                    Spacer()
                                    Button("重试") { Task { await load(quiet: true) } }
                                        .font(.footnote.weight(.medium))
                                        .foregroundColor(C.bar)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        Section {
                            Button {
                                selectedType = CategoryNode(id: "", name: "全部文档", depth: 0)
                            } label: {
                                HStack {
                                    Label("全部文档", systemImage: "doc.text.magnifyingglass")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                        }
                        .listRowBackground(C.surface)

                        Section("知识分类") {
                            if types.isEmpty {
                                Text("暂无细分知识分类，可点上方查看全部文档")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(types) { t in
                                Button {
                                    selectedType = t
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: t.depth == 0 ? "folder.fill" : "folder")
                                            .font(.subheadline)
                                            .foregroundStyle(t.depth == 0 ? C.bar : C.sub)
                                        Text(t.name)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.leading, CGFloat(min(t.depth, 4)) * 16)
                                    .contentShape(Rectangle())
                                }
                            }
                        }
                        .listRowBackground(C.surface)
                    }
                    .listStyle(.insetGrouped)
                    .hideScrollBackground()
                    .background(C.bg)
                    .softScrollEdges(.vertical)
                    .refreshable { await load(quiet: true) }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .push(item: $selectedType) { t in
            KnowledgeDocScreen(typeId: t.id, typeName: t.name)
        }
        .task {
            if !hasLoaded { await load() }
        }
    }

    private func load(quiet: Bool = false) async {
        let reqID = UUID()
        loadRequestID = reqID
        if !quiet || !hasLoaded { loading = true }
        error = nil
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledgeType/tree", ["type": "active"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let roots = Self.extractNodes(raw)
            var flattened: [CategoryNode] = []
            var seen = Set<String>()
            func walk(_ nodes: [[String: Any]], depth: Int) {
                for node in nodes {
                    let id = Net.str(node, "id")
                    let rawName = Net.str(node, "name")
                    let label = rawName.isEmpty ? Net.str(node, "label") : rawName
                    let text = label.isEmpty ? Net.str(node, "text") : label
                    if !id.isEmpty && seen.insert(id).inserted {
                        flattened.append(CategoryNode(id: id, name: text.isEmpty ? id : text, depth: depth))
                    }
                    let children = Self.extractNodes(node["children"] as Any)
                    if !children.isEmpty {
                        walk(children, depth: depth + 1)
                    }
                }
            }
            walk(roots, depth: 0)
            if flattened.isEmpty && !Net.isOK(raw) && !(raw is [Any]) {
                throw APIError.message(Net.message(raw, fallback: "读取知识分类失败"))
            }
            types = flattened
            hasLoaded = true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                self.error = error.localizedDescription
            }
        }
    }

    private static func extractNodes(_ value: Any) -> [[String: Any]] {
        if let arr = value as? [[String: Any]] { return arr }
        if let str = value as? String,
           let data = str.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return extractNodes(decoded)
        }
        if let dict = value as? [String: Any] {
            for key in ["result", "rows", "data", "list"] {
                if let nested = dict[key] {
                    let parsed = extractNodes(nested)
                    if !parsed.isEmpty { return parsed }
                }
            }
            if !Net.str(dict, "id").isEmpty { return [dict] }
        }
        return []
    }
}

// MARK: - 知识库文档

struct KnowledgeDocScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let typeId: String
    let typeName: String

    @State private var rows: [GenericRow] = []
    @State private var selectedDoc: GenericRow?
    @State private var query = ""
    @State private var loading = false
    @State private var hasLoaded = false
    @State private var updatedAt: Date?
    @State private var loadRequestID = UUID()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: typeName, back: { dismiss() })
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索文档", text: $query)
                    .submitLabel(.search)
                    .disableAutocorrection(true)
                    .onSubmit { Task { await load() } }
                if !query.isEmpty {
                    Button {
                        query = ""
                        Task { await load() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, query.isEmpty ? 14 : 4)
            .frame(minHeight: 38)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            PullRefreshScrollView(
                updatedAt: updatedAt,
                centerShortContent: !(loading && rows.isEmpty) && rows.isEmpty,
                refresh: { await load(quiet: true) }
            ) {
                if loading && rows.isEmpty {
                    WorkOrderSkeletonList(count: 4)
                } else if rows.isEmpty {
                    VStack(spacing: 10) {
                        EmptyHint(
                            text: error ?? (trimmedQuery.isEmpty ? "该分类下暂无文档" : "未找到包含「\(trimmedQuery)」的文档")
                        )
                        if error != nil {
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                        } else if !trimmedQuery.isEmpty {
                            Button("清除搜索") {
                                query = ""
                                Task { await load() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } else {
                    LazyVStack(spacing: 10) {
                        if let error {
                            HStack(spacing: 8) {
                                Text(error).font(.footnote).foregroundColor(C.dangerRed)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await load(quiet: true) } }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.bordered)
                            }
                            .padding(.horizontal, 4)
                        }
                        ForEach(rows) { r in
                            Button {
                                selectedDoc = r
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    AdaptiveIconBadge(
                                        content: .symbol("doc.text.fill"),
                                        accent: C.bar,
                                        size: 32
                                    )
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(r.title)
                                                .font(.system(size: 15.5, weight: .medium)).foregroundColor(C.text)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            if !r.status.isEmpty && r.status != "1" {
                                                let statusLabel = r.status == "0" ? "草稿" : r.status
                                                StatusPill(text: statusLabel, color: C.sub)
                                            }
                                        }
                                        if !r.subtitle.isEmpty {
                                            Text(r.subtitle)
                                                .font(.system(size: 13)).foregroundColor(C.sub)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(12)
                                .elevatedCard(cornerRadius: 14, shadowRadius: 5)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .disabled(Net.str(r.raw, "id").isEmpty)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .push(item: $selectedDoc) { doc in
            KnowledgeAttachmentScreen(documentID: Net.str(doc.raw, "id"), title: doc.title)
        }
        .task {
            if !hasLoaded { await load() }
        }
    }

    private func load(quiet: Bool = false) async {
        let reqID = UUID()
        loadRequestID = reqID
        if !quiet || !hasLoaded { loading = true }
        error = nil
        if !quiet { rows = [] }
        defer {
            if loadRequestID == reqID { loading = false }
        }
        do {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledge/searchDocument",
                ["typeId": typeId, "page": "1", "rows": "100", "status": "1",
                 "roleIds": Net.shared.roleIDs.joined(separator: ","),
                 "versiontag": "latest", "comment": trimmed, "sort": "insdt", "isAsc": "false"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let arr = Self.extractRows(raw)
            if arr.isEmpty && !Net.isOK(raw) && !(raw is [Any]) {
                throw APIError.message(Net.message(raw, fallback: "读取文档列表失败"))
            }
            var seen = Set<String>()
            rows = arr.enumerated().compactMap { idx, item in
                let row = GenericRow.from(item, index: idx)
                return seen.insert(row.id).inserted ? row : nil
            }
            hasLoaded = true
            updatedAt = Date()
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                self.error = error.localizedDescription
            }
        }
    }

    private static func extractRows(_ value: Any) -> [[String: Any]] {
        if let arr = value as? [[String: Any]] { return arr }
        if let str = value as? String,
           let data = str.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return extractRows(decoded)
        }
        if let d = value as? [String: Any] {
            for k in ["rows", "result", "list", "data"] {
                if let nested = d[k] {
                    let parsed = extractRows(nested)
                    if !parsed.isEmpty { return parsed }
                }
            }
        }
        return []
    }
}

// MARK: - 设备查询

struct EquipmentSearchScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var unitOverride = ""
    var sectionId = ""
    var sectionName = ""
    var onSelect: (([String: Any]) -> Void)? = nil
    @State private var keyword = ""
    @State private var equipmentClass = ""
    @State private var classes: [FormOption] = []
    @State private var rows: [[String: Any]] = []
    @State private var page = 0
    @State private var hasMore = false
    @State private var activeKeyword = ""
    @State private var activeClass = ""
    @State private var activeUnit = ""
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var lastFailedWasNextPage = false
    @State private var updatedAt: Date?
    @State private var lastLoadedKey = ""
    @State private var searchRequestID = UUID()
    @State private var selectedEquipment: IdentifiableEquipmentRow?

    private let pageSize = 20

    private var effectiveUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private struct IdentifiableEquipmentRow: Identifiable {
        let id: String
        let index: Int
        let data: [String: Any]
    }

    private var indexedRows: [IdentifiableEquipmentRow] {
        var seen = Set<String>()
        return rows.enumerated().map { idx, row in
            let rawID = Net.str(row, "id")
            let stableID = (!rawID.isEmpty && seen.insert(rawID).inserted) ? rawID : "eq-\(idx)"
            return IdentifiableEquipmentRow(id: stableID, index: idx, data: row)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchBlueHeader(
                placeholder: "搜索设备名称",
                text: $keyword,
                onBack: { dismiss() },
                onSubmit: { Task { await search() } },
                onClear: { Task { await search() } }
            )
            if !sectionName.isEmpty {
                Label(sectionName, systemImage: "mappin")
                    .font(.subheadline).foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.top, 8)
            }
            HStack(spacing: 8) {
                Menu {
                    Button { selectClass("") } label: {
                        if equipmentClass.isEmpty { Label("全部类型", systemImage: "checkmark") }
                        else { Text("全部类型") }
                    }
                    ForEach(classes) { item in
                        Button { selectClass(item.id) } label: {
                            if equipmentClass == item.id { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                } label: {
                    HStack {
                        Text(classes.first { $0.id == equipmentClass }?.name ?? "全部类型")
                            .font(.subheadline)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(C.sub)
                    }
                    .foregroundColor(.primary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                    .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
                }

                if onSelect == nil && unitOverride.isEmpty && app.orgUnits.count > 1 {
                    Menu {
                        ForEach(app.orgUnits) { node in
                            Button {
                                if app.unit != node.id {
                                    Haptics.selection()
                                    app.unit = node.id
                                }
                            } label: {
                                let indent = String(repeating: "　", count: min(node.depth, 3))
                                let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                                let label = "\(indent)\(prefix)\(node.name)"
                                if app.unit == node.id { Label(label, systemImage: "checkmark") }
                                else { Text(label) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(app.unitName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(C.bar)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: 132, minHeight: 40)
                        .liquidGlassChip(selected: false)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            let showInitialLoading = loading && updatedAt == nil && rows.isEmpty
            PullRefreshScrollView(updatedAt: updatedAt,
                                  centerShortContent: !showInitialLoading && rows.isEmpty,
                                  refresh: {
                                      if classes.isEmpty { Task { await loadClasses() } }
                                      await search(quiet: true)
                                  }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if rows.isEmpty {
                    if let error = error {
                        EmptyHint(
                            text: error,
                            systemImage: "exclamationmark.triangle",
                            isError: true,
                            actionTitle: "重试",
                            action: {
                                Task {
                                    if classes.isEmpty { await loadClasses() }
                                    await search()
                                }
                            }
                        )
                    } else if hasMore {
                        EmptyHint(
                            text: "当前页设备均已过滤，可继续加载下一页",
                            systemImage: "gearshape.2",
                            actionTitle: "加载下一页",
                            action: { Task { await search(nextPage: true) } }
                        )
                    } else {
                        EmptyHint(
                            text: onSelect != nil && !sectionId.isEmpty && activeKeyword.isEmpty
                                ? "该工艺段暂无可选设备" : "未找到设备",
                            systemImage: "gearshape.2"
                        )
                    }
                } else {
                    let items = indexedRows
                    LazyVStack(spacing: 10) {
                        ForEach(items) { item in
                            let row = item.data
                            let name = Net.str(row, "equipmentname")
                            Button {
                                Haptics.selection()
                                if let onSelect = onSelect {
                                    onSelect(row)
                                    dismiss()
                                } else {
                                    selectedEquipment = item
                                }
                            } label: {
                                equipmentRow(row, name: name)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .onAppear {
                                if hasMore && !loading && item.index >= items.count - 3 {
                                    Task { await search(nextPage: true) }
                                }
                            }
                        }
                        ListPaginationFooter(
                            loadingMore: loadingMore,
                            hasMore: hasMore,
                            error: error,
                            count: items.count,
                            itemUnit: "台设备",
                            onLoadMore: {
                                Task { await search(nextPage: error == nil ? true : lastFailedWasNextPage, quiet: error != nil && !lastFailedWasNextPage) }
                            }
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)
                }
            }
            .softScrollEdges(.bottom)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(item: $selectedEquipment) { item in
            EquipmentCardScreen(equipment: item.data)
                .environmentObject(app)
        }
        .task(id: [effectiveUnit, String(app.foregroundRefresh)]) {
            let key = "\(effectiveUnit)|\(app.foregroundRefresh)"
            if updatedAt != nil && error == nil && lastLoadedKey == key { return }
            async let list: Void = search(quiet: updatedAt != nil && activeUnit == effectiveUnit)
            async let filters: Void = loadClasses()
            _ = await (list, filters)
            if error == nil {
                lastLoadedKey = key
            }
        }
    }

    private func selectClass(_ id: String) {
        Haptics.selection()
        equipmentClass = id
        Task { await search() }
    }

    private func equipmentRow(_ row: [String: Any], name: String) -> some View {
        let level = Net.str(Net.dict(row["equipmentLevel"]), "levelname")
        let configuredType = Net.str(Net.dict(row["equipmentTypeNumber"]), "name")
        let type = configuredType.isEmpty ? Net.str(Net.dict(row["equipmentClass"]), "name") : configuredType
        let section = Net.str(Net.dict(row["processSection"]), "name")
        let statuses = ["0": "停用", "1": "在用", "2": "封存", "3": "报废待处理"]
        let status = statuses[Net.str(row, "equipmentstatus")] ?? "未知"
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 6)
                if !level.isEmpty { StatusPill(text: level, color: C.bar) }
                StatusPill(text: status, color: status == "在用" ? C.okGreen : .secondary)
            }
            .padding(12)
            Divider()
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    equipmentField("设备编号", Net.str(row, "equipmentcardid"), monospaced: true)
                    equipmentField("工艺位置", section)
                    equipmentField("制造厂家", Net.str(row, "equipmentmanufacturer"))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 10) {
                    equipmentField("设备类型", type)
                    equipmentField("规格型号", Net.str(row, "equipmentmodelname"))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
        }
        .foregroundColor(C.text)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04)
    }

    private func equipmentField(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        let cleaned = PlantReadingValue.clean(value)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundColor(C.sub)
            Group {
                if monospaced {
                    Text(cleaned.isEmpty ? "—" : cleaned).font(.system(size: 14).monospacedDigit())
                } else {
                    Text(cleaned.isEmpty ? "—" : cleaned).font(.system(size: 14))
                }
            }
            .foregroundColor(cleaned.isEmpty ? C.sub : C.text)
            .multilineTextAlignment(.leading)
        }
    }

    private func loadClasses() async {
        do {
            let data = try await Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentClass/getEquipmentClassTree.do", [:])
            try Task.checkCancellation()
            classes = FormOption.treeOptions(from: data, users: false).filter { FormOption.showsProcessItem($0.name) }
        } catch {
            // 保留已加载的设备分类，避免瞬时网络抖动清空筛选项
        }
    }

    private func search(nextPage: Bool = false, quiet: Bool = false) async {
        if nextPage && loading { return }
        let reqID = UUID()
        searchRequestID = reqID
        let targetUnit = effectiveUnit
        let targetClass = equipmentClass
        let requestedNextPage = nextPage && targetUnit == activeUnit && targetClass == activeClass
        let requestedPage = requestedNextPage ? page + 1 : 1
        let query = requestedNextPage ? activeKeyword : keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterChanged = query != activeKeyword || targetClass != activeClass || targetUnit != activeUnit
        if !requestedNextPage && (!quiet || filterChanged) {
            rows = []
            page = 0
            hasMore = false
            updatedAt = nil
        }
        loading = true
        loadingMore = requestedNextPage
        error = nil
        lastFailedWasNextPage = false
        defer {
            if searchRequestID == reqID {
                loading = false
                loadingMore = false
            }
        }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/getList.do",
                ["unitId": targetUnit, "search_name": query, "page": String(requestedPage),
                 "rows": String(pageSize), "pSectionId": sectionId, "equipmentCardClass": targetClass,
                 "sort": "insdt", "order": "desc"])
            try Task.checkCancellation()
            guard searchRequestID == reqID else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let records: Any = result["rows"] ?? root["rows"] ?? result["list"] ?? raw
            guard let received = Net.objectRows(records) else {
                throw APIError.message("未获取到设备列表")
            }
            var current = requestedNextPage ? rows : []
            var ids = Set(current.map { Net.str($0, "id") })
            current.append(contentsOf: received.filter {
                let id = Net.str($0, "id")
                let name = Net.str($0, "equipmentname")
                let section = Net.str(Net.dict($0["processSection"]), "name")
                return !id.isEmpty && FormOption.showsProcessItem(name) && FormOption.showsProcessItem(section)
                    && ids.insert(id).inserted
            })
            rows = current
            page = requestedPage
            activeKeyword = query
            activeClass = targetClass
            activeUnit = targetUnit
            if !requestedNextPage { updatedAt = Date() }
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && searchRequestID == reqID {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = requestedNextPage
            }
        }
    }
}
