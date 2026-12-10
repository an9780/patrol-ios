import SwiftUI

// MARK: - 异常处理（严格照 res/layout/fragment_fault.xml 还原）

enum FaultTab: String, CaseIterable, Identifiable {
    case abnormity    = "异常上报"
    case repairTask   = "检修工单"
    case maintainTask = "维修工单"
    case dispose      = "异常处置"
    case dispatch     = "调度单"

    var id: String { rawValue }

    var path: String {
        switch self {
        case .abnormity:    return "SIPAIIS_DataCenter/maintenance/abnormity/getList.do"
        case .repairTask:   return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .maintainTask: return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .dispose:      return "SIPAIIS_Equipment/maintenance/getTaskList.do"
        case .dispatch:     return "SIPAIIS_DataCenter/work/processAdjustment/getTaskList.do"
        }
    }

    /// 照 j5/a.smali 里的真实参数
    func params(unit: String, search: String, page: Int = 1, pageSize: Int = 20) -> [String: String] {
        let p = String(page)
        let r = String(pageSize)
        switch self {
        case .abnormity:
            return ["unitId": unit, "page": p, "rows": r, "status": "2",
                    "pSectionId": "", "search_name": search, "sort": "insdt", "order": "desc"]
        case .repairTask:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "0"]
        case .maintainTask:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "2"]
        case .dispose:
            return ["page": p, "rows": r, "searchName": search,
                    "sort": "insdt", "order": "desc", "searchType": "3"]
        case .dispatch:
            return ["page": p, "rows": r, "sort": "insdt",
                    "order": "desc", "taskIds": ""]
        }
    }
}

@MainActor
final class FaultStore: ObservableObject {
    @Published var rows: [GenericRow] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private let pageSize = 20
    private var requestNumber = 0
    private var filter: Filter?
    private var cache: [Filter: [GenericRow]] = [:]

    private struct Filter: Equatable, Hashable {
        let tab: FaultTab
        let unit: String
        let search: String
    }

    func load(tab: FaultTab, unit: String, search: String, nextPage: Bool = false) async {
        let next = Filter(tab: tab, unit: unit, search: search)
        let sameFilter = filter == next
        if nextPage {
            guard sameFilter, !loading, hasMore else { return }
        } else {
            guard !loading || !sameFilter else { return }
        }
        if !sameFilter {
            filter = next
            rows = cache[next] ?? []
            page = rows.isEmpty ? 0 : 1
            hasMore = false
            updatedAt = nil
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        loading = true
        error = nil
        defer { if requestNumber == request { loading = false } }
        do {
            let raw = try await Net.shared.query(tab.path, tab.params(unit: unit, search: search, page: requestedPage, pageSize: pageSize))
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            guard let decoded = FaultStore.rows(from: raw, tab: tab) else {
                throw APIError.message(Net.message(raw, fallback: "工单列表刷新失败"))
            }
            if nextPage {
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: decoded.filter { seen.insert($0.id).inserted })
            } else {
                rows = decoded
                cache[next] = decoded
                updatedAt = Date()
            }
            page = requestedPage
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !decoded.isEmpty && (total > 0 ? page * pageSize < total : decoded.count == pageSize)
        } catch {
            if requestNumber == request && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    static func rows(from raw: Any, tab: FaultTab) -> [GenericRow]? {
        let root = Net.dict(raw)
        let records = Net.objectRows(raw) ?? ["content1", "result", "rows", "list", "data"].lazy
            .compactMap { key in Net.objectRows(root[key]) ?? Net.objectRows(Net.dict(root[key])["rows"]) }
            .first
        guard let arr = records else { return nil }
        let decoded: [GenericRow] = arr.compactMap { row in
            if tab == .abnormity {
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return nil }
                return GenericRow(id: id, title: Net.str(row, "abnormityDescription"),
                                  subtitle: Net.str(row, "insdt"), status: "", raw: row)
            }
            let task = Net.dict(row["task"])
            let taskId = Net.str(task, "id")
            let entity = Net.dict(row["businessEntity"])
            guard !taskId.isEmpty else { return nil }
            let problem = Net.str(entity, "problemcontent")
            let title = problem.isEmpty ? Net.str(entity, "contents") : problem
            return GenericRow(id: taskId, title: title,
                              subtitle: Net.str(task, "createTime"), status: Net.str(task, "name"), raw: row)
        }
        return arr.isEmpty || !decoded.isEmpty ? decoded : nil
    }
}

struct FaultScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = FaultStore()
    @State private var tab: FaultTab = .abnormity
    @State private var visitedDispatch = false
    @State private var search = ""
    @State private var showHistory = false
    @State private var showReport = false

    var body: some View {
        VStack(spacing: 0) {
            // ── 标题栏：顶部渐变 + 液态玻璃交互胶囊 ──
            AdaptiveGlassContainer(spacing: 8) {
                HStack(spacing: 0) {
                    Group {
                        if app.orgUnits.count > 1 {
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
                                HeaderGlassPill(subtlePillOnLegacy: true) {
                                    HStack(spacing: 3) {
                                        Text(app.unitName)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 9, weight: .semibold))
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                }
                                .padding(.leading, 10)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                        } else {
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                    Text("异常处理")
                        .font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                    Button {
                        showHistory = true
                    } label: {
                        HeaderGlassPill {
                            Text("历史记录")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                        .padding(.trailing, 10)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: 52)
            .background(
                LinearGradient(colors: [Color(hex: 0x2F56F6), C.bar], startPoint: .top, endPoint: .bottom),
                ignoresSafeAreaEdges: .top
            )

            // ── 搜索行：轻量胶囊搜索栏 + 上报入口 ──
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    TextField("搜索异常或工单", text: $search)
                        .font(.system(size: 14))
                        .submitLabel(.search)
                        .onSubmit { Task { await reload() } }
                    if !search.isEmpty {
                        Button {
                            search = ""
                            Task { await reload() }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .adaptiveSearchField()

                Button {
                    if app.isAggregateUnit {
                        app.show("非厂级单位，请先在顶部切换至具体厂区后再上报异常")
                    } else {
                        showReport = true
                    }
                } label: {
                    Label("上报", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 24)
                }
                .adaptiveGlassButton(prominent: true, tint: C.bar)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            // ── 5 个页签：轻量零离屏着色胶囊条，点击自动居中滚入视口 ──
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(FaultTab.allCases) { t in
                            let isSelected = tab == t
                            Button {
                                guard tab != t else { return }
                                Haptics.selection()
                                tab = t
                                if t == .dispatch { visitedDispatch = true }
                                withAnimation(.easeOut(duration: 0.20)) {
                                    proxy.scrollTo(t.id, anchor: .center)
                                }
                                if t != .dispatch {
                                    Task { await reload() }
                                }
                            } label: {
                                Text(t.rawValue)
                                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundColor(isSelected ? .white : C.bar)
                                    .padding(.horizontal, 15)
                                    .frame(height: 34)
                                    .liquidGlassChip(selected: isSelected, tint: C.bar)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            .id(t.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
            }

            // ── 列表区：保留调度单实例避免切换重建卡顿 ──
            ZStack {
                faultList
                    .opacity(tab == .dispatch ? 0 : 1)
                    .allowsHitTesting(tab != .dispatch)
                    .accessibilityHidden(tab == .dispatch)
                    .zIndex(tab == .dispatch ? 0 : 1)

                if tab == .dispatch || visitedDispatch {
                    DispatchScreen(keyword: search)
                        .environmentObject(app)
                        .opacity(tab == .dispatch ? 1 : 0)
                        .allowsHitTesting(tab == .dispatch)
                        .accessibilityHidden(tab != .dispatch)
                        .zIndex(tab == .dispatch ? 1 : 0)
                }
            }
            .transaction { $0.animation = nil }
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .push(isPresented: $showReport) {
            FaultReportScreen().environmentObject(app)
        }
        .push(isPresented: $showHistory) {
            HistoryListScreen(abnormal: tab == .abnormity).environmentObject(app)
        }
        .task(id: [app.unit, String(app.foregroundRefresh)]) { await reload() }
    }

    private var faultList: some View {
        PullRefreshScrollView(updatedAt: store.updatedAt, centerShortContent: store.rows.isEmpty,
                              refresh: { await reload() }) {
            if store.loading && store.rows.isEmpty {
                ProgressView()
            } else if store.rows.isEmpty {
                EmptyHint(text: store.error ?? "暂无工单")
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            } else {
                LazyVStack(spacing: 10) {
                    if let error = store.error {
                        Text(error).font(.footnote).foregroundColor(C.sub)
                    }
                    ForEach(store.rows) { row in
                        NavigationLink {
                            destination(for: row).hideTabBar()
                        } label: {
                            faultRow(row)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                    }
                    if store.loading {
                        ProgressView().padding()
                    } else if store.hasMore {
                        Button("加载更多") { Task { await reload(nextPage: true) } }
                            .frame(minHeight: 44)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
        .background(C.bg)
    }

    private func faultRow(_ r: GenericRow) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text(r.title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(C.text).lineLimit(2)
                if !r.subtitle.isEmpty {
                    Text(r.subtitle).font(.system(size: 12)).foregroundColor(C.sub)
                }
            }
            Spacer()
            if !r.status.isEmpty {
                Text(statusText(r.status))
                    .font(.system(size: 12)).foregroundColor(C.bar)
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(C.doingBg).cornerRadius(11)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
    }

    private func statusText(_ s: String) -> String {
        switch s {
        case "1": return "进行中"
        case "2": return "已完成"
        case "3": return "已关闭"
        default:  return s
        }
    }

    @ViewBuilder
    private func destination(for r: GenericRow) -> some View {
        switch tab {
        case .abnormity:
            FaultDetailScreen(report: r) { Task { await reload() } }
        case .dispose, .repairTask, .maintainTask:
            FaultAuditScreen(order: r, title: tab.rawValue) { Task { await reload() } }
        case .dispatch:
            EmptyView()
        }
    }

    private func reload(nextPage: Bool = false) async {
        guard tab != .dispatch else { return }
        await store.load(tab: tab, unit: app.unit, search: search, nextPage: nextPage)
    }
}
