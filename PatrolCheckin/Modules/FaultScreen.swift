import SwiftUI

// MARK: - 异常处理（严格照 res/layout/fragment_fault.xml 还原）

enum FaultTab: String, CaseIterable, Identifiable {
    case abnormity    = "异常上报"
    case repairTask   = "检修工单"
    case maintainTask = "维修工单"
    case dispose      = "异常处置"
    case dispatch     = "调度单"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .abnormity:    return "上报"
        case .repairTask:   return "检修"
        case .maintainTask: return "维修"
        case .dispose:      return "处置"
        case .dispatch:     return "调度"
        }
    }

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
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    @Published private(set) var hasLoadedCurrent = false
    private var page = 0
    private let pageSize = 20
    private var requestNumber = 0
    private var inFlight = false
    private var filter: Filter?
    private var cache: [Filter: [GenericRow]] = [:]
    private var cacheDates: [Filter: Date] = [:]

    private struct Filter: Equatable, Hashable {
        let tab: FaultTab
        let unit: String
        let search: String
    }

    /// 切换页签时同步应用缓存或骨架态，避免异步 Task 启动前出现 1 帧空态闪烁
    func prepareTabSwitch(tab: FaultTab, unit: String, search: String) {
        let next = Filter(tab: tab, unit: unit, search: search)
        guard filter != next else { return }
        requestNumber += 1
        inFlight = false
        loadingMore = false
        filter = next
        error = nil
        lastFailedWasNextPage = false
        if let cached = cache[next] {
            rows = cached
            hasLoadedCurrent = true
            updatedAt = cacheDates[next]
            page = cached.isEmpty ? 0 : 1
            loading = false
        } else {
            rows = []
            hasLoadedCurrent = false
            updatedAt = nil
            page = 0
            loading = true
        }
        hasMore = false
    }

    func removeRow(id: String) {
        rows.removeAll { $0.id == id }
        if let filter {
            cache[filter]?.removeAll { $0.id == id }
        }
    }

    func load(tab: FaultTab, unit: String, search: String, nextPage: Bool = false) async {
        let next = Filter(tab: tab, unit: unit, search: search)
        let sameFilter = filter == next
        if nextPage {
            guard sameFilter, !inFlight, hasMore else { return }
        } else {
            guard !inFlight || !sameFilter else { return }
        }
        if !sameFilter {
            prepareTabSwitch(tab: tab, unit: unit, search: search)
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        inFlight = true
        loading = true
        loadingMore = nextPage
        error = nil
        lastFailedWasNextPage = false
        defer {
            if requestNumber == request {
                inFlight = false
                loading = false
                loadingMore = false
            }
        }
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
                let now = Date()
                cacheDates[next] = now
                updatedAt = now
                hasLoadedCurrent = true
            }
            page = requestedPage
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !decoded.isEmpty && (total > 0 ? page * pageSize < total : decoded.count == pageSize)
        } catch {
            if requestNumber == request && !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = nextPage
            }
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
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var store = FaultStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var tab: FaultTab = .abnormity
    @State private var visitedDispatch = false
    @State private var dispatchRefreshTrigger = 0
    @State private var search = ""
    @State private var lastLoadedKey = ""
    @State private var tabLoadTask: Task<Void, Never>?

    private func openFaultReport() {
        Haptics.selection()
        if app.isAggregateUnit {
            app.show("请先在顶部选择具体厂区后再上报异常", style: .warning)
        } else {
            app.pushRoot(.faultReport)
        }
    }

    @ViewBuilder
    private var headerComposeAction: some View {
        if tab == .dispatch {
            Menu {
                Button {
                    openFaultReport()
                } label: {
                    Label("异常上报", systemImage: "exclamationmark.triangle")
                }
                Button {
                    Haptics.selection()
                    app.pushRootView {
                        ScheduleCreateScreen(onCreated: {
                            dispatchRefreshTrigger += 1
                        })
                        .environmentObject(app)
                    }
                } label: {
                    Label("新增调度单", systemImage: "doc.badge.plus")
                }
            } label: {
                if #available(iOS 26.0, *) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .liquidGlassVividHeader(in: Circle(), interactive: true, fillOpacity: 0.16)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                } else {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .accessibilityLabel("新增或上报")
        } else {
            HeaderGlassCircleButton(
                systemName: "square.and.pencil",
                accessibilityLabel: "上报异常",
                fontSize: 15.5,
                hitWidth: 38
            ) {
                openFaultReport()
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // ── 标题栏：顶部渐变 + 统一液态玻璃容器（厂区切换 + 历史 + 精简撰写上报入口）──
            ZStack {
                Text("异常处理")
                    .font(.system(size: 17.5, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 108)
                    .accessibilityAddTraits(.isHeader)

                AdaptiveGlassContainer(spacing: 6) {
                    HStack(spacing: 0) {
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
                                            .accessibilityHidden(true)
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                }
                                .frame(maxWidth: 100, minHeight: 44, alignment: .leading)
                            }
                            .accessibilityLabel("切换厂区")
                            .accessibilityValue(app.unitName)
                            .padding(.leading, 10)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 4) {
                            Button {
                                Haptics.selection()
                                app.pushRoot(.historyList(abnormal: tab == .abnormity))
                            } label: {
                                HeaderGlassPill {
                                    Text("历史")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                }
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                            .accessibilityLabel("历史记录")

                            headerComposeAction
                        }
                        .padding(.trailing, 8)
                    }
                }
            }
            .frame(minHeight: BlueHeader.standardHeight)
            .background(
                C.headerGradient,
                ignoresSafeAreaEdges: .top
            )
            .overlay(alignment: .bottom) {
                if colorScheme == .dark {
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.5)
                }
            }

            // ── 搜索行 ──
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(tab == .abnormity ? "搜索异常记录" : "搜索\(tab.rawValue)", text: $search)
                    .font(.system(size: 15))
                    .submitLabel(.search)
                    .onSubmit { Task { await reload() } }
                if !search.isEmpty {
                    Button {
                        search = ""
                        Task { await reload() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, search.isEmpty ? 12 : 4)
            .frame(minHeight: 38)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            // ── 5 个页签：原生系统 UISegmentedControl（iOS 26/27 真正 120Hz 可拖动液态玻璃放大镜，无裁切）──
            Picker("工单分类", selection: $tab) {
                ForEach(FaultTab.allCases) { item in
                    Text(item.shortTitle).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .onChange(of: tab) { newTab in
                Haptics.selection()
                tabLoadTask?.cancel()
                if newTab == .dispatch {
                    visitedDispatch = true
                } else {
                    store.prepareTabSwitch(tab: newTab, unit: app.unit, search: search)
                    tabLoadTask = Task { await reload() }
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
                    DispatchScreen(keyword: search, refreshTrigger: dispatchRefreshTrigger)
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
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .onDisappear { tabLoadTask?.cancel() }
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.faultListRevision)]) {
            Task { await userDirectory.ensureLoaded() }
            guard tab != .dispatch else { return }
            let key = "\(app.unit)|\(app.foregroundRefresh)|\(app.faultListRevision)"
            if store.hasLoadedCurrent && store.error == nil && lastLoadedKey == key { return }
            lastLoadedKey = key
            await reload()
        }
    }

    private var faultList: some View {
        let showInitialLoading = store.loading && !store.hasLoadedCurrent && store.rows.isEmpty
        return PullRefreshScrollView(updatedAt: store.updatedAt,
                                     centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                     refresh: { await reload() }) {
            if showInitialLoading {
                WorkOrderSkeletonList()
            } else if store.rows.isEmpty {
                EmptyHint(
                    text: store.error ?? (search.isEmpty ? "暂无工单" : "未找到匹配「\(search)」的工单"),
                    systemImage: store.error == nil && !search.isEmpty ? "magnifyingglass" : nil,
                    isError: store.error != nil,
                    actionTitle: store.error != nil ? "重新加载" : (search.isEmpty ? nil : "清除搜索"),
                    action: store.error != nil
                        ? { Task { await reload() } }
                        : (search.isEmpty ? nil : { search = ""; Task { await reload() } })
                )
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(store.rows) { row in
                        Button {
                            app.pushRootView {
                                destination(for: row)
                            }
                        } label: {
                            faultRow(row)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .onAppear {
                            if store.hasMore && !store.loading && row.id == store.rows.last?.id {
                                Task { await reload(nextPage: true) }
                            }
                        }
                    }
                    ListPaginationFooter(
                        loadingMore: store.loadingMore,
                        hasMore: store.hasMore,
                        error: store.error,
                        count: store.rows.count,
                        onLoadMore: { Task { await reload(nextPage: store.error == nil ? true : store.lastFailedWasNextPage) } }
                    )
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
        .background(C.bg)
    }

    private func faultRow(_ r: GenericRow) -> some View {
        let entity = Net.dict(r.raw["businessEntity"])
        let task = Net.dict(r.raw["task"])
        let nestedAbnormal = Net.dict(entity["abnormity"]).isEmpty ? Net.dict(entity["abnormal"]) : Net.dict(entity["abnormity"])
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: tab == .abnormity ? [r.raw] : [entity, nestedAbnormal, r.raw, task],
            userDirectory: userDirectory.namesByID
        )
        let displayTime = issuerInfo.time.isEmpty ? WorkOrderIssuerInfo.cleanTimestamp(r.subtitle) : issuerInfo.time
        let effectiveInfo = WorkOrderIssuerInfo(person: issuerInfo.person, time: displayTime)
        let issuerLabel = tab == .abnormity ? "上报" : "下发"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(r.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !r.status.isEmpty {
                    StatusPill(text: statusText(r.status), color: C.barAccent)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }
            if !effectiveInfo.isEmpty {
                WorkOrderIssuerLine(label: issuerLabel, info: effectiveInfo)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
        .accessibilityElement(children: .combine)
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
            FaultDetailScreen(report: r) {
                store.removeRow(id: r.id)
                Task { await reload() }
            }
        case .dispose, .repairTask, .maintainTask:
            FaultAuditScreen(order: r, title: tab.rawValue) {
                store.removeRow(id: r.id)
                Task { await reload() }
            }
        case .dispatch:
            EmptyView()
        }
    }

    private func reload(nextPage: Bool = false) async {
        guard tab != .dispatch else { return }
        if !nextPage {
            lastLoadedKey = "\(app.unit)|\(app.foregroundRefresh)|\(app.faultListRevision)"
        }
        await store.load(tab: tab, unit: app.unit, search: search, nextPage: nextPage)
        userDirectory.learn(from: store.rows.flatMap { row -> [[String: Any]] in
            [row.raw, Net.dict(row.raw["businessEntity"]), Net.dict(row.raw["task"])]
        })
    }
}
