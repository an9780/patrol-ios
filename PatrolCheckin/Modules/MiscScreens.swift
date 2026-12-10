import CommonCrypto
import SwiftUI
import WebKit

// MARK: - 设置

struct SettingsScreen: View {
    @EnvironmentObject var app: AppState
    @State private var showChangePwd = false
    @State private var showAbout = false

    var body: some View {
        List {
            Section(header: Text("账号")) {
                HStack {
                    Text("姓名"); Spacer()
                    Text(app.caption).foregroundColor(C.sub)
                }
                HStack {
                    Text("账号"); Spacer()
                    Text(app.user).foregroundColor(C.sub)
                }
                HStack {
                    Text("单位"); Spacer()
                    Text(app.unit).foregroundColor(C.sub)
                }
            }
            Section(header: Text("操作")) {
                Button("修改密码") { showChangePwd = true }
                Button("关于软件") { showAbout = true }
            }
            Section {
                Button("退出登录", role: .destructive) { app.logout() }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("设置")
        .sheet(isPresented: $showChangePwd) {
            ChangePasswordScreen().environmentObject(app)
        }
        .fullScreenCover(isPresented: $showAbout) {
            AboutScreen()
        }
    }
}

struct ChangePasswordScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var confirmPwd = ""
    @State private var busy = false
    @State private var message: String?
    @State private var ok = false

    var body: some View {
        StackNavigation {
            Form {
                Section(header: Text("原密码")) {
                    SecureField("原密码", text: $oldPwd)
                }
                Section(header: Text("新密码"), footer: Text("8-20 位，须同时包含大写字母、小写字母、数字和特殊符号。")) {
                    SecureField("新密码（8-20位，含大小写/数字/符号）", text: $newPwd)
                    SecureField("确认新密码", text: $confirmPwd)
                }
                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            Text(ok ? "修改成功" : "确认修改")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || oldPwd.isEmpty || newPwd.isEmpty || newPwd != confirmPwd)
                    if let m = message {
                        Text(m).font(.footnote).foregroundColor(ok ? .green : .red)
                    }
                }
            }
            .dismissKeyboardOnDrag()
            .navigationTitle("修改密码")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private static func isValidPassword(_ password: String) -> Bool {
        let pattern = #"^(?![A-Za-z0-9]+$)(?![a-z0-9\W]+$)(?![A-Za-z\W]+$)(?![A-Z0-9\W]+$)[a-zA-Z0-9\W]{8,20}$"#
        return password.range(of: pattern, options: .regularExpression) != nil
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
        guard newPwd == confirmPwd else { message = "两次密码不一致"; return }
        guard Self.isValidPassword(newPwd) else {
            message = "新密码须为 8-20 位，且同时包含大写字母、小写字母、数字和符号"
            return
        }
        guard let encOld = Self.encryptPassword(oldPwd),
              let encNew = Self.encryptPassword(newPwd),
              let encConfirm = Self.encryptPassword(confirmPwd) else {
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
            }
            message = success ? "密码已修改" : Net.message(raw, fallback: "密码修改失败")
        } catch {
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
        let id = UUID()
        let icon: String
        let color: Color
        let title: String
        let detail: String
    }

    private struct TipItem: Identifiable {
        let id = UUID()
        let icon: String
        let title: String
        let detail: String
    }

    private let features: [FeatureItem] = [
        FeatureItem(icon: "checkmark.seal.fill", color: Color(hex: 0x2748F1),
                    title: "巡检打卡", detail: "查看日常与临时巡检任务，支持现场定位打卡、设备巡检记录、图片补充及任务备注。"),
        FeatureItem(icon: "video.fill", color: Color(hex: 0x1E88E5),
                    title: "视频监控", detail: "支持厂区摄像头实时预览与历史录像回放，内置拉伸全屏、双指缩放平移、快进倍速与一键截图。"),
        FeatureItem(icon: "waveform.path.ecg", color: Color(hex: 0x00897B),
                    title: "生产监视", detail: "实时查看各厂区水质、水量、仪表与设备运行指标，点击测点可追溯历史趋势曲线。"),
        FeatureItem(icon: "wrench.and.screwdriver.fill", color: Color(hex: 0xFB8C00),
                    title: "异常与工单", detail: "现场异常一键上报并生成缺陷，支持维修/保养工单审批、备件登记与附件即时预览。"),
        FeatureItem(icon: "arrow.triangle.branch", color: Color(hex: 0x5E35B1),
                    title: "调度管理", detail: "随时发起和审核生产调度申请，完整记录审批节点与现场照片凭证。"),
        FeatureItem(icon: "bell.badge.fill", color: Color(hex: 0xE53935),
                    title: "报警与知识库", detail: "按时段与级别检索、确认历史报警，随时查阅工艺文档、操作规程与设备档案。")
    ]

    private let tips: [TipItem] = [
        TipItem(icon: "hand.draw", title: "流畅手势", detail: "任意子页面均支持从屏幕左边缘右滑返回；监控画面支持双指捏合、双击放大与单指拖动。"),
        TipItem(icon: "arrow.clockwise", title: "下拉刷新", detail: "首页、巡检任务、工单、报警与监控列表均支持下拉获取最新厂区数据。"),
        TipItem(icon: "lock.shield", title: "状态保持", detail: "切换后台后自动保持登录与当前厂区状态，并在返回前台时自动同步最新任务。")
    ]

    var body: some View {
        VStack(spacing: 0) {
            Text("关于软件")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 64)
                .frame(maxWidth: .infinity, minHeight: 54)
                .overlay(alignment: .leading) {
                    closeButton.padding(.leading, 16)
                }
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 10) {
                        Image("moudle_ipatrol_logo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 78, height: 78)
                            .padding(12)
                            .background(.background, in: RoundedRectangle(cornerRadius: 24))
                            .shadow(color: .black.opacity(0.06), radius: 10, y: 4)
                            .accessibilityHidden(true)
                        Text(displayName)
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text("智慧水务 · 厂区运营与巡检移动平台")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, verticalSizeClass == .compact ? 14 : 26)
                    .padding(.horizontal, 16)
                    .background {
                        RoundedRectangle(cornerRadius: 22)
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
                                Image(systemName: item.icon)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(item.color)
                                    .frame(width: 34, height: 34)
                                    .background(item.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                                    .accessibilityHidden(true)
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
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    VStack(alignment: .leading, spacing: 12) {
                        Label("使用技巧", systemImage: "lightbulb.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        ForEach(Array(tips.enumerated()), id: \.element.id) { index, tip in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: tip.icon)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(C.bar)
                                    .frame(width: 24, height: 24)
                                    .accessibilityHidden(true)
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
                                Divider().padding(.leading, 34)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))

                    VStack(spacing: 4) {
                        Text("专注一线水务运维，让巡检、监控与工单协同更高效")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text("当前版本 \(version)")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .softScrollEdges(.top)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    @ViewBuilder private var closeButton: some View {
        if #available(iOS 26.0, *) {
            Button { dismiss() } label: { closeGlyph }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("返回")
        } else {
            Button { dismiss() } label: {
                closeGlyph.background(.thinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
        }
    }

    private var closeGlyph: some View {
        Image(systemName: "chevron.left")
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }
}

// MARK: - 内置网页（ChatWebActivity / GuideMenuActivity）

struct WebScreen: View {
    let urlString: String
    let title: String

    var body: some View {
        WebView(urlString: urlString)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct WebView: UIViewRepresentable {
    let urlString: String

    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.allowsBackForwardNavigationGestures = true
        if let u = URL(string: urlString) {
            w.load(URLRequest(url: u))
        }
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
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
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "知识库", back: { dismiss() })
            Group {
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if types.isEmpty {
                    VStack(spacing: 12) {
                        EmptyHint(text: error ?? "暂无知识分类")
                        Button("重试") { Task { await load() } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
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
                        .buttonStyle(.plain)

                        ForEach(types) { t in
                            Button {
                                selectedType = t
                            } label: {
                                HStack {
                                    Label(t.name, systemImage: t.depth == 0 ? "folder" : "folder.fill")
                                        .foregroundStyle(.primary)
                                        .padding(.leading, CGFloat(min(t.depth, 4)) * 16)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .softScrollEdges(.vertical)
                    .refreshable { await load() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .push(item: $selectedType) { t in
            KnowledgeDocScreen(typeId: t.id, typeName: t.name)
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledgeType/tree", ["type": "active"])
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
            types = flattened
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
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
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Group {
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rows.isEmpty {
                    VStack(spacing: 10) {
                        EmptyHint(text: error ?? "该分类下暂无文档")
                        if error != nil {
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    LoadableList(items: rows, empty: "暂无文档") { r in
                        Button {
                            selectedDoc = r
                        } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 0) {
                                    Image("icon_statement")
                                        .resizable().scaledToFit()
                                        .padding(2).frame(width: 20, height: 20)
                                    Text(r.status)
                                        .font(.system(size: 12))
                                        .foregroundColor(Color(hex: 0x9A9B9C))
                                        .frame(height: 20, alignment: .center)
                                    Spacer()
                                }
                                .frame(height: 20)
                                Text(r.title)
                                    .font(.system(size: 16)).foregroundColor(.black)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(r.subtitle)
                                    .font(.system(size: 13)).foregroundColor(C.grayText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(12)
                            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(Net.str(r.raw, "id").isEmpty)
                    }
                    .refreshable { await load() }
                    .dismissKeyboardOnDrag()
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .push(item: $selectedDoc) { doc in
            KnowledgeAttachmentScreen(documentID: Net.str(doc.raw, "id"), title: doc.title)
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        error = nil
        rows = []
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledge/searchDocument",
                ["typeId": typeId, "page": "1", "rows": "100", "status": "1",
                 "roleIds": Net.shared.roleIDs.joined(separator: ","),
                 "versiontag": "latest", "comment": query, "sort": "insdt", "isAsc": "false"])
            let arr = Self.extractRows(raw)
            rows = arr.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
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
    @State private var loading = false
    @State private var error: String?
    @State private var updatedAt: Date?

    private let pageSize = 20

    var body: some View {
        VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16) {
                        dismiss()
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundColor(C.sub)
                        TextField("点击输入名称搜索", text: $keyword)
                            .font(.subheadline)
                            .submitLabel(.search)
                            .onSubmit { Task { await search() } }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                Task { await search() }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.94), in: Capsule())
                    Button {
                        Task { await search() }
                    } label: {
                        HeaderGlassPill {
                            Text("搜索")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(loading)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: 52)
            .background(
                LinearGradient(colors: [Color(hex: 0x2F56F6), C.bar], startPoint: .top, endPoint: .bottom),
                ignoresSafeAreaEdges: .top
            )
            if !sectionName.isEmpty {
                Label(sectionName, systemImage: "mappin")
                    .font(.subheadline).foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.top, 10)
            }
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Menu {
                        Button("全部类型") { selectClass("") }
                        ForEach(classes) { item in
                            Button(item.name) { selectClass(item.id) }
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
                        .frame(minHeight: 38)
                        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
                    }
                    .disabled(loading)

                    if onSelect == nil && app.orgUnits.count > 1 {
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
                            .frame(maxWidth: 132, minHeight: 38)
                            .liquidGlassChip(selected: false)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            PullRefreshScrollView(updatedAt: updatedAt, refresh: { await search() }) {
                LazyVStack(spacing: 10) {
                    ForEach(rows.indices, id: \.self) { idx in
                        let row = rows[idx]
                        let name = Net.str(row, "equipmentname")
                        let rowID = Net.str(row, "id").isEmpty ? "eq-\(idx)" : Net.str(row, "id")
                        if let onSelect = onSelect {
                            Button {
                                onSelect(row)
                                dismiss()
                            } label: {
                                equipmentRow(row, name: name)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(rowID)
                        } else {
                            NavigationLink {
                                EquipmentCardScreen(equipment: row)
                            } label: {
                                equipmentRow(row, name: name)
                            }
                            .buttonStyle(.plain)
                            .id(rowID)
                        }
                    }
                    if loading { ProgressView().padding() }
                    if let error = error {
                        Text(error).foregroundColor(C.sub).padding(8)
                        Button("重试") { Task { await search() } }
                    } else if rows.isEmpty && !loading {
                        EmptyHint(text: onSelect != nil && !sectionId.isEmpty && activeKeyword.isEmpty
                                  ? "该工艺段暂无可选设备" : "未找到设备")
                    }
                    if hasMore && !loading {
                        Button("加载更多") { Task { await search(nextPage: true) } }
                            .padding(8)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: [app.unit, String(app.foregroundRefresh)]) {
            async let list: Void = search()
            async let filters: Void = loadClasses()
            _ = await (list, filters)
        }
    }

    private func selectClass(_ id: String) {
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
            HStack {
                Text(name).font(.system(size: 17))
                Spacer(minLength: 6)
                if !level.isEmpty { badge(level, color: .red) }
                badge(status, color: status == "在用" ? .green : .gray)
            }
            .padding(12)
            Divider()
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    equipmentField("设备编号", Net.str(row, "equipmentcardid"))
                    equipmentField("工艺位置", section)
                    equipmentField("制造厂家", Net.str(row, "equipmentmanufacturer"), fallback: "厂商暂未录入")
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
        .foregroundColor(.black)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.05)
    }

    private func badge(_ name: String, color: Color) -> some View {
        Text(name)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func equipmentField(_ label: String, _ value: String, fallback: String = "暂未配置") -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 13)).foregroundColor(C.sub)
            Text(value.isEmpty || value == "null" ? fallback : value)
                .font(.system(size: 14))
        }
    }

    private func loadClasses() async {
        do {
            let data = try await Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentClass/getEquipmentClassTree.do", [:])
            classes = FormOption.treeOptions(from: data, users: false).filter { FormOption.showsProcessItem($0.name) }
        } catch {
            classes = []
        }
    }

    private func search(nextPage: Bool = false) async {
        guard !loading else { return }
        let requestedPage = nextPage ? page + 1 : 1
        let query = nextPage ? activeKeyword : keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/getList.do",
                ["unitId": app.unit, "search_name": query, "page": String(requestedPage),
                 "rows": String(pageSize), "pSectionId": sectionId, "equipmentCardClass": equipmentClass,
                 "sort": "insdt", "order": "desc"])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let records: Any = result["rows"] ?? root["rows"] ?? result["list"] ?? raw
            guard let received = Net.objectRows(records) else {
                throw APIError.message("后台未返回设备列表")
            }
            var current = nextPage ? rows : []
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
            if !nextPage { updatedAt = Date() }
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
