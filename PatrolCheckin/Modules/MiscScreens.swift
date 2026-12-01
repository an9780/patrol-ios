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
    @Environment(\.presentationMode) private var presentation

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var confirmPwd = ""
    @State private var busy = false
    @State private var message: String?
    @State private var ok = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("原密码")) {
                    SecureField("原密码", text: $oldPwd)
                }
                Section(header: Text("新密码")) {
                    SecureField("新密码（8-20位，含字母数字符号）", text: $newPwd)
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
            .navigationTitle("修改密码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { presentation.wrappedValue.dismiss() }
                }
            }
        }
    }

    private func submit() async {
        guard newPwd == confirmPwd else { message = "两次密码不一致"; return }
        let replacement = newPwd
        busy = true
        message = nil
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Base/user/saveChangePassword.do",
                ["oldPassword": oldPwd, "newPassword": replacement, "userid": Net.shared.userid])
            let d = Net.dict(raw)
            let success = Net.isOK(raw)
            ok = success
            if success { app.passwordDidChange(replacement) }
            message = success ? "密码已修改" : (Net.str(d, "msg").isEmpty
                                              ? String(describing: raw).prefix(120).description
                                              : Net.str(d, "msg"))
        } catch {
            message = error.localizedDescription
        }
        busy = false
    }
}

struct AboutScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private let revision = Bundle.main.object(forInfoDictionaryKey: "PatrolBuildRevision") as? String
    private let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "运营管理"
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"

    private var buildLabel: String {
        guard let revision, !revision.isEmpty else { return build }
        return "\(build) · \(revision.prefix(7))"
    }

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
                VStack(spacing: 20) {
                    VStack(spacing: 10) {
                        Image("moudle_ipatrol_logo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 76, height: 76)
                            .padding(12)
                            .background(.background, in: RoundedRectangle(cornerRadius: 24))
                            .accessibilityHidden(true)
                        Text(displayName)
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Text("版本 \(version)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, verticalSizeClass == .compact ? 12 : 28)
                    .background {
                        RoundedRectangle(cornerRadius: 22)
                            .fill(LinearGradient(
                                colors: [C.bar.opacity(0.13), C.bar.opacity(0.03)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ))
                    }

                    VStack(spacing: 0) {
                        DisclosureGroup {
                            Text("查看每日巡检任务、完成点位打卡，查询设备、历史报警和监测曲线，以及上报异常、处理工单。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                                .padding(.bottom, 12)
                        } label: {
                            Label("功能介绍", systemImage: "list.bullet.rectangle")
                                .frame(minHeight: 48)
                                .foregroundStyle(.primary)
                        }
                        Divider()
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 10) {
                                info("构建版本", value: buildLabel)
                                info("服务端", value: "omp.gdgyep.com")
                            }
                            .padding(.top, 4)
                            .padding(.bottom, 12)
                        } label: {
                            Label("版本信息", systemImage: "info.circle")
                                .frame(minHeight: 48)
                                .foregroundStyle(.primary)
                        }
                        Divider()
                    }
                    .padding(.horizontal, 4)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }

    private func info(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            Text(value).font(.subheadline.monospacedDigit()).textSelection(.enabled)
        }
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
                    .refreshable { await load() }
                }
            }
        }
        .background(C.bg)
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
                "SIPAIIS_LIBRARY/knowledgeType/tree", ["active": "1"])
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
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Group {
                if loading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rows.isEmpty {
                    EmptyHint(text: error ?? "该分类下暂无文档")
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
                            .padding(5)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.white))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .disabled(Net.str(r.raw, "id").isEmpty)
                    }
                }
            }
        }
        .background(C.bg)
        .navigationBarHidden(true)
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
            self.error = error.localizedDescription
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

    private let pageSize = 20

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "arrow.left").foregroundColor(.white)
                }
                .accessibilityLabel("返回")
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(C.sub)
                    TextField("点击输入名称搜索", text: $keyword)
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                }
                .padding(8).background(Color.white).clipShape(Capsule())
                Button("搜索") { Task { await search() } }
                    .foregroundColor(.white).disabled(loading)
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(C.bar, ignoresSafeAreaEdges: .top)
            if !sectionName.isEmpty {
                Label(sectionName, systemImage: "mappin")
                    .font(.subheadline).foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.top, 10)
            }
            Menu {
                Button("全部") { selectClass("") }
                ForEach(classes) { item in
                    Button(item.name) { selectClass(item.id) }
                }
            } label: {
                HStack {
                    Text(classes.first { $0.id == equipmentClass }?.name ?? "全部")
                    Spacer()
                    Image(systemName: "chevron.down").foregroundColor(C.sub)
                }
                .foregroundColor(.black)
                .padding(.horizontal, 14)
                .frame(minHeight: 38)
                .background(Color.white)
            }
            .disabled(loading)
            .padding(8)

            PullRefreshScrollView(refresh: { await search() }) {
                LazyVStack(spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        let name = Net.str(row, "equipmentname")
                        if let onSelect = onSelect {
                            Button {
                                onSelect(row)
                                dismiss()
                            } label: {
                                equipmentRow(row, name: name)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            NavigationLink {
                                EquipmentCardScreen(equipment: row)
                            } label: {
                                equipmentRow(row, name: name)
                            }
                            .buttonStyle(.plain)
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
                .padding(.horizontal, 7)
            }
        }
        .background(C.bg)
        .navigationBarHidden(true)
        .task(id: app.unit) {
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
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .shadow(color: .black.opacity(0.1), radius: 2, y: 1)
    }

    private func badge(_ name: String, color: Color) -> some View {
        Text(name)
            .font(.system(size: 13))
            .foregroundColor(color)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(color.opacity(0.16)).cornerRadius(4)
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
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
